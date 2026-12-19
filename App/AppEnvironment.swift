import Foundation
import KokoCore

/// Composition root: builds and owns the app's long-lived services.
@MainActor
final class AppEnvironment {
    static let shared = AppEnvironment()

    let ptpProbe = PTPProbe()

    private init() {}

    func start() {
        runLaunchProbeIfRequested()
    }

    /// `-KokoProbeHost <ip>` on launch runs the PTP probe once. Lets scripts
    /// check the Simulator ↔ vcam path without touching the UI.
    private func runLaunchProbeIfRequested() {
        guard let host = UserDefaults.standard.string(forKey: "KokoProbeHost"), !host.isEmpty else { return }
        Task { await ptpProbe.run(host: host) }
    }
}
