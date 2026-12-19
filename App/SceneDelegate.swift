import KokoCore
import KokoShared
import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        let home = HomeViewController(environment: AppEnvironment.shared)
        window.rootViewController = UINavigationController(rootViewController: home)
        window.makeKeyAndVisible()
        self.window = window

        if let url = connectionOptions.urlContexts.first?.url { open(url) }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { open(url) }
    }

    private func open(_ url: URL) {
        guard let link = DeepLink(url: url) else {
            Log.app.error("Ignoring unknown URL \(url.absoluteString)")
            return
        }
        // Routing lands with the screens it targets (M1/M2).
        Log.app.info("Deep link \(String(describing: link))")
    }
}
