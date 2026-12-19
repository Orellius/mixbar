import Foundation
import OSLog
import ServiceManagement

enum LoginItem {
    private static let log = Logger(subsystem: "com.orellius.mixbar", category: "login")

    /// Generic embedding check: nested helper bundles should let the enclosing host app own login.
    static var isEmbedded: Bool {
        Bundle.main.bundleURL.path.contains("/Contents/Helpers/")
    }

    static var isEnabled: Bool {
        !isEmbedded && SMAppService.mainApp.status == .enabled
    }

    static func toggle() {
        guard !isEmbedded else { return }
        do {
            if isEnabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            log.error("login item toggle failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
