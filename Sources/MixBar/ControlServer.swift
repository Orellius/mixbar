import Combine
import Darwin
import Foundation
import MixerCore
import OSLog

/// Same-user UNIX domain socket server speaking line-delimited JSON.
/// All file descriptors and DispatchSources are owned strictly by `ioQueue`, keyed by monotonic
/// `clientID: UInt64` (never raw FDs across queues), and closed inside `setCancelHandler`.
@MainActor
final class ControlServer {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent("com.orellius.mixbar", isDirectory: true)
    }

    static var socketPath: String {
        directory.appendingPathComponent("control.sock").path
    }

    private let log = Logger(subsystem: "com.orellius.mixbar", category: "control")
    private let ioQueue = DispatchQueue(label: "com.orellius.mixbar.control.io")
    private let model: MixerCoordinator
    private let ioState = IOState()
    private var changes: AnyCancellable?
    private var lastSent: ControlSnapshot?
    private var pushScheduled = false
    private var subscriberCount = 0

    init(model: MixerCoordinator) {
        self.model = model
    }

    func start() {
        do {
            try FileManager.default.createDirectory(
                at: Self.directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            log.error("failed to create support directory: \(error.localizedDescription, privacy: .public)")
            return
        }

        let path = Self.socketPath
        let queue = ioQueue
        let state = ioState
        let logger = log
        let onLine: @Sendable (UInt64, Data) -> Void = { [weak self] clientID, line in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.handle(line: line, from: clientID)
                }
            }
        }
        let onSubscriberCount: @Sendable (Int) -> Void = { [weak self] count in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.applySubscriberCount(count)
                }
            }
        }

        ioQueue.async {
            state.startListening(
                path: path,
                queue: queue,
                log: logger,
                onLine: onLine,
                onSubscriberCount: onSubscriberCount
            )
        }

        changes = model.objectWillChange.sink { [weak self] _ in
            self?.schedulePush()
        }
    }

    func stop() {
        changes?.cancel()
        changes = nil
        let state = ioState
        let path = Self.socketPath
        let queue = ioQueue
        // Called only during applicationWillTerminate; no ioQueue task blocks on @MainActor.
        queue.sync {
            state.stopAll(unlinkPath: path, queue: queue)
        }
    }

    private func applySubscriberCount(_ count: Int) {
        let clamped = max(0, count)
        guard clamped != subscriberCount else { return }
        subscriberCount = clamped
        model.setExternalWatcherCount(clamped)
        if clamped == 0 {
            lastSent = nil
        }
    }

    private func handle(line: Data, from clientID: UInt64) {
        switch ControlProtocol.parse(line: line, boostEnabled: model.boostEnabled) {
        case .failure(let error):
            send(ControlReply(ok: false, error: error.message), to: clientID)
        case .success(let command):
            execute(command, from: clientID)
        }
    }

    private func execute(_ command: ControlCommand, from clientID: UInt64) {
        func replyOK() {
            send(ControlReply(ok: true, state: model.controlSnapshot()), to: clientID)
        }
        func replyFail(_ reason: String) {
            send(ControlReply(ok: false, error: reason), to: clientID)
        }

        switch command {
        case .state:
            replyOK()
        case .subscribe:
            let state = ioState
            let queue = ioQueue
            let snapshot = model.controlSnapshot()
            guard var framed = try? JSONEncoder().encode(ControlReply(ok: true, state: snapshot)) else { return }
            framed.append(0x0A)
            let data = framed
            ioQueue.async {
                state.markSubscribedAndSend(clientID: clientID, reply: data, queue: queue)
            }
        case .setLevel(let bundleId, let slider):
            guard model.setSlider(slider, for: bundleId) else {
                return replyFail("no audible app with bundleId \(bundleId)")
            }
            replyOK()
        case .mute(let bundleId, let muted):
            guard model.setMuted(muted, for: bundleId) else {
                return replyFail("no audible app with bundleId \(bundleId)")
            }
            replyOK()
        case .setAppDevice(let bundleId, let uid):
            guard model.setTargetOutput(uid: uid, for: bundleId) else {
                return replyFail("no audible app or invalid device for \(bundleId)")
            }
            replyOK()
        case .setDevice(let uid):
            guard model.selectOutput(uid: uid) else {
                return replyFail("no output device with uid \(uid)")
            }
            replyOK()
        case .setMainVolume(let level):
            guard model.mainVolume != nil else {
                return replyFail("this output has no software volume")
            }
            model.setMainVolume(level)
            replyOK()
        case .setMainMute(let muted):
            model.setMainMuted(muted)
            replyOK()
        case .setBassBoost(let level):
            guard model.currentOutputUID != nil else {
                return replyFail("no output device")
            }
            model.setBassBoost(level)
            replyOK()
        case .setBoost(let enabled):
            model.setBoostEnabled(enabled)
            replyOK()
        case .reset:
            model.resetAll()
            replyOK()
        }
    }

    private func schedulePush() {
        guard subscriberCount > 0, !pushScheduled else { return }
        pushScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.pushScheduled = false
            self?.pushSnapshot()
        }
    }

    private func pushSnapshot() {
        guard subscriberCount > 0 else { return }
        let snapshot = model.controlSnapshot()
        guard snapshot != lastSent else { return }
        guard var data = try? JSONEncoder().encode(ControlEvent(state: snapshot)) else { return }
        data.append(0x0A)
        let payload = data
        lastSent = snapshot
        let state = ioState
        let queue = ioQueue
        ioQueue.async {
            state.broadcastToSubscribers(payload, queue: queue)
        }
    }

    private func send(_ payload: some Encodable, to clientID: UInt64) {
        guard var data = try? JSONEncoder().encode(payload) else { return }
        data.append(0x0A)
        let framed = data
        let state = ioState
        let queue = ioQueue
        ioQueue.async {
            state.write(framed, to: clientID, queue: queue)
        }
    }
}

// MARK: - Queue-Confined Socket State

private final class IOState: @unchecked Sendable {
    private final class Client {
        let id: UInt64
        let fd: Int32
        let source: DispatchSourceRead
        var inbox = Data()
        var subscribed = false

        init(id: UInt64, fd: Int32, source: DispatchSourceRead) {
            self.id = id
            self.fd = fd
            self.source = source
        }
    }

    private var listenFD: Int32 = -1
    private var listenSource: DispatchSourceRead?
    private var nextClientID: UInt64 = 1
    private var clients: [UInt64: Client] = [:]
    private var onLine: ((UInt64, Data) -> Void)?
    private var onSubscriberCount: ((Int) -> Void)?

    func startListening(
        path: String,
        queue: DispatchQueue,
        log: Logger,
        onLine: @escaping @Sendable (UInt64, Data) -> Void,
        onSubscriberCount: @escaping @Sendable (Int) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(queue))
        self.onLine = onLine
        self.onSubscriberCount = onSubscriberCount

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else {
            log.error("socket path exceeds sun_path limit (\(bytes.count) bytes)")
            return
        }
        withUnsafeMutableBytes(of: &address.sun_path) { field in
            field.copyBytes(from: bytes)
            field[bytes.count] = 0
        }

        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log.error("socket() failed: \(errno)")
            return
        }
        setNonBlocking(fd)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let bound = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            log.error("bind/listen failed: \(errno)")
            close(fd)
            return
        }
        if chmod(path, 0o600) != 0 {
            log.warning("chmod 0600 on socket failed: \(errno)")
        }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPending(queue: queue)
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        listenSource = source
        log.info("control socket listening")
    }

    func stopAll(unlinkPath: String, queue: DispatchQueue) {
        dispatchPrecondition(condition: .onQueue(queue))
        let existing = Array(clients.values)
        clients.removeAll()
        for client in existing {
            client.source.cancel()
        }
        if let listenSource {
            listenSource.cancel()
            self.listenSource = nil
        } else if listenFD >= 0 {
            close(listenFD)
        }
        listenFD = -1
        unlink(unlinkPath)
    }

    func markSubscribedAndSend(clientID: UInt64, reply: Data, queue: DispatchQueue) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let client = clients[clientID] else { return }
        if !client.subscribed {
            client.subscribed = true
            notifySubscriberCount()
        }
        write(reply, to: clientID, queue: queue)
    }

    func broadcastToSubscribers(_ data: Data, queue: DispatchQueue) {
        dispatchPrecondition(condition: .onQueue(queue))
        let subIDs = clients.values.filter(\.subscribed).map(\.id)
        for id in subIDs {
            write(data, to: id, queue: queue)
        }
    }

    func write(_ data: Data, to clientID: UInt64, queue: DispatchQueue) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let client = clients[clientID] else { return }
        let fd = client.fd
        var sent = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n > 0 {
                    sent += n
                    continue
                }
                if n < 0 && errno == EINTR {
                    continue
                }
                break
            }
        }
        if sent < data.count {
            drop(clientID: clientID, queue: queue)
        }
    }

    private func acceptPending(queue: DispatchQueue) {
        while listenFD >= 0 {
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            adopt(fd: clientFD, queue: queue)
        }
    }

    private func adopt(fd: Int32, queue: DispatchQueue) {
        setNonBlocking(fd)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let id = nextClientID
        nextClientID &+= 1
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        clients[id] = Client(id: id, fd: fd, source: source)

        source.setEventHandler { [weak self] in
            self?.readAvailable(from: id, queue: queue)
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
    }

    private func readAvailable(from clientID: UInt64, queue: DispatchQueue) {
        guard let client = clients[clientID] else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(client.fd, &buffer, buffer.count)
            if n > 0 {
                client.inbox.append(contentsOf: buffer[0..<n])
                if client.inbox.count > 64 * 1024 {
                    if let reply = try? JSONEncoder().encode(ControlReply(ok: false, error: "request too long")) {
                        var framed = reply
                        framed.append(0x0A)
                        write(framed, to: clientID, queue: queue)
                    }
                    drop(clientID: clientID, queue: queue)
                    return
                }
                while let newline = client.inbox.firstIndex(of: 0x0A) {
                    let line = Data(client.inbox[client.inbox.startIndex..<newline])
                    client.inbox.removeSubrange(client.inbox.startIndex...newline)
                    if !line.isEmpty {
                        onLine?(clientID, line)
                    }
                }
                continue
            }
            if n < 0 && errno == EINTR {
                continue
            }
            if n < 0 && errno == EAGAIN {
                return
            }
            drop(clientID: clientID, queue: queue)
            return
        }
    }

    private func drop(clientID: UInt64, queue: DispatchQueue) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let client = clients.removeValue(forKey: clientID) else { return }
        let wasSubscribed = client.subscribed
        client.source.cancel()
        if wasSubscribed {
            notifySubscriberCount()
        }
    }

    private func notifySubscriberCount() {
        let count = clients.values.filter(\.subscribed).count
        onSubscriberCount?(count)
    }

    private func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }
}
