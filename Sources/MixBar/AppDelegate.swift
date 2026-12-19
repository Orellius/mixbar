import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    private let model = MixerCoordinator()
    private let popover = NSPopover()
    private lazy var controlServer = ControlServer(model: model)

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(
            systemSymbolName: "slider.vertical.3",
            accessibilityDescription: "MixBar"
        )
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item

        let view = MixerPopoverView(model: model, onQuit: { NSApp.terminate(nil) })
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        controlServer.start()
    }

    @objc private func statusItemClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem?.button else { return }
        model.popoverOpened()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func openPopoverFromExternal() {
        NSApp.activate()
        if popover.isShown {
            popover.contentViewController?.view.window?.makeKey()
        } else {
            showPopover()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.contains(where: { $0.scheme?.lowercased() == "mixbar" }) else { return }
        openPopoverFromExternal()
    }

    func popoverDidClose(_ notification: Notification) {
        model.popoverClosed()
    }

    private func showContextMenu() {
        let menu = NSMenu()
        if !LoginItem.isEmbedded {
            let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
            loginItem.target = self
            loginItem.state = LoginItem.isEnabled ? .on : .off
            menu.addItem(loginItem)
        }
        let resetItem = NSMenuItem(title: "Reset All Levels", action: #selector(resetAll), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)
        menu.addItem(.separator())
        menu.addItem(
            NSMenuItem(
                title: "Quit MixBar",
                action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q"
            )
        )
        if let button = statusItem?.button {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
        }
    }

    @objc private func toggleLogin() { LoginItem.toggle() }
    @objc private func resetAll() { model.resetAll() }

    func applicationWillTerminate(_ notification: Notification) {
        controlServer.stop()
        model.shutdown()
    }
}

@main
enum MixBarEntry {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
