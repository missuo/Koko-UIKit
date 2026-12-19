import KokoCore
import KokoShared
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        Log.bootstrap()
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        Log.app.notice("Launch \(version) (\(build))")

        // Built before any scene exists: from M1 on it owns the CoreBluetooth
        // central, which must be recreated immediately on a background relaunch
        // for state restoration.
        AppEnvironment.shared.start()
        KokoActivityControl.onStop = {
            AppEnvironment.shared.coordinator.stopUntilForeground()
        }
        return true
    }

    /// Swiping Koko away while it runs in the background (geotagging) lands
    /// here: end the Live Activity so nothing stays on screen for a dead app.
    func applicationWillTerminate(_ application: UIApplication) {
        Log.app.notice("terminating")
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await LiveActivityCoordinator.endAllActivities()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}
