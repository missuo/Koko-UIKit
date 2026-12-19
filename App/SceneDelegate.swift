import KokoCore
import KokoShared
import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var navigation: UINavigationController?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        let home = HomeViewController(environment: AppEnvironment.shared)
        let navigation = UINavigationController(rootViewController: home)
        navigation.navigationBar.prefersLargeTitles = true
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        self.navigation = navigation

        if let url = connectionOptions.urlContexts.first?.url { open(url) }
        #if DEBUG
        openDebugScreenIfRequested()
        #endif
    }

    #if DEBUG
    /// `-KokoDebugScreen gallery|remote|transfers|settings|autosave|pairing`:
    /// seeds a Wi-Fi-only camera when none exists and opens that screen.
    /// For Simulator checks against vcam (with `-KokoCameraHost <ip>`).
    private func openDebugScreenIfRequested() {
        guard let screen = UserDefaults.standard.string(forKey: "KokoDebugScreen"), let navigation else { return }
        let environment = AppEnvironment.shared
        if environment.cameras.cameras.isEmpty {
            _ = environment.makePairingModel().addWiFiOnlyCamera(name: "vcam", ssid: nil, password: nil)
        }
        let next: UIViewController? = switch screen {
        case "gallery": GalleryViewController(model: environment.makeGalleryModel(), environment: environment)
        case "remote": RemoteViewController(model: environment.makeRemoteModel())
        case "transfers": TransfersViewController(environment: environment)
        case "settings": SettingsViewController(environment: environment)
        case "autosave": AutoSaveViewController(environment: environment)
        case "receive": ReceiveViewController(environment: environment)
        case "glyphs": CameraGlyphPreviewController()
        case "download":
            // Queue every photo on the card, then show the queue.
            {
                let gallery = environment.makeGalleryModel()
                Task {
                    await gallery.open()
                    await gallery.download(gallery.handles)
                    gallery.close()
                }
                return TransfersViewController(environment: environment)
            }()
        default: nil
        }
        if let next { navigation.pushViewController(next, animated: false) }
    }
    #endif

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { open(url) }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        AppEnvironment.shared.coordinator.resumeIfStopped()
        AppEnvironment.shared.liveActivity.setForeground(true)
    }

    func sceneWillResignActive(_ scene: UIScene) {
        AppEnvironment.shared.liveActivity.setForeground(false)
    }

    private func open(_ url: URL) {
        guard let link = DeepLink(url: url) else {
            Log.app.error("Ignoring unknown URL \(url.absoluteString)")
            return
        }
        Log.app.info("Deep link \(String(describing: link))")
        guard let navigation else { return }
        navigation.presentedViewController?.dismiss(animated: false)
        navigation.popToRootViewController(animated: false)
        let environment = AppEnvironment.shared
        switch link {
        case .home:
            break
        case .camera(let id):
            if let camera = environment.cameras.camera(id), environment.coordinator.camera?.id != id {
                environment.activate(camera)
            }
        case .transfers:
            navigation.pushViewController(TransfersViewController(environment: environment), animated: false)
        }
    }
}
