import FujiBLE
import Foundation
import KokoCore

/// Composition root: builds and owns the app's long-lived services.
///
/// Created from `application(_:didFinishLaunchingWithOptions:)` before any
/// scene, because the CoreBluetooth central must exist immediately on a
/// background relaunch for state restoration to hand back the peripheral.
@MainActor
final class AppEnvironment {
    static let shared = AppEnvironment()

    let settings = Settings()
    let cameras = CameraStore()
    let central = BLECentral()
    let geotag = GeotagService()
    let downloadIndex = DownloadIndex()
    let coordinator: CameraCoordinator
    let transfers: TransferManager
    let receive: ReceiveService
    let autoSave: AutoSaveService
    let liveActivity: LiveActivityCoordinator
    let ptpProbe = PTPProbe()

    private var started = false

    private init() {
        coordinator = CameraCoordinator(central: central, store: cameras, settings: settings, geotag: geotag)
        transfers = TransferManager(settings: settings, index: downloadIndex)
        receive = ReceiveService(coordinator: coordinator, transfers: transfers)
        autoSave = AutoSaveService(transfers: transfers, store: cameras, settings: settings)
        liveActivity = LiveActivityCoordinator(coordinator: coordinator, geotag: geotag, transfers: transfers, settings: settings)
    }

    func start() {
        guard !started else { return }
        started = true
        transfers.register(coordinator)
        if let camera = cameras.activeCamera {
            coordinator.activate(camera)
        }
        liveActivity.start()
        runLaunchProbeIfRequested()
    }

    func makePairingModel() -> PairingModel {
        PairingModel(central: central, store: cameras, coordinator: coordinator, settings: settings)
    }

    func makeGalleryModel() -> GalleryModel {
        GalleryModel(coordinator: coordinator, transfers: transfers)
    }

    func makeRemoteModel() -> RemoteModel {
        RemoteModel(coordinator: coordinator)
    }

    /// Switch the Bluetooth link to another paired camera.
    func activate(_ camera: PairedCamera) {
        coordinator.activate(camera)
    }

    func forget(_ camera: PairedCamera) {
        if coordinator.camera?.id == camera.id { coordinator.deactivate() }
        cameras.remove(camera.id)
        if let next = cameras.activeCamera { coordinator.activate(next) }
    }

    /// `-KokoProbeHost <ip>` on launch runs the PTP probe once. Lets scripts
    /// check the Simulator ↔ vcam path without touching the UI.
    private func runLaunchProbeIfRequested() {
        guard let host = UserDefaults.standard.string(forKey: "KokoProbeHost"), !host.isEmpty else { return }
        Task { await ptpProbe.run(host: host) }
    }
}
