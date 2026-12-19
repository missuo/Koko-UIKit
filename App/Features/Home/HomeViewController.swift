import FujiBLE
import KokoCore
import UIKit

/// Camera home: the active camera's status and the feature entries.
///
/// `updateProperties()` reads the observable models; UIKit re-runs it when
/// any of them change, and it reconfigures the affected cells.
final class HomeViewController: UICollectionViewController {
    private enum Section: Int, CaseIterable {
        case camera, actions, more, developer
    }

    private enum Item: Hashable {
        case pairPrompt
        case camera
        case wifiStatus
        case gallery, remote, shutter, receive, transfers
        case autoSave
        case ptpProbe
    }

    private let environment: AppEnvironment
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private var clock: Timer?

    init(environment: AppEnvironment) {
        self.environment = environment
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.headerMode = .supplementary
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Koko"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "gearshape"), primaryAction: UIAction { [weak self] _ in self?.showSettings() }
        )
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "plus"), primaryAction: UIAction { [weak self] _ in self?.showPairing() }
        )
        navigationItem.leftBarButtonItem?.accessibilityLabel = String(localized: "Add camera")
        configureDataSource()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Relative times ("2 min ago") are not observable; refresh them.
        clock = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconfigure([.camera]) }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        clock?.invalidate()
        clock = nil
    }

    override func updateProperties() {
        super.updateProperties()
        let coordinator = environment.coordinator
        // Touch everything the cells show so changes re-run this method.
        _ = (coordinator.camera, coordinator.blePhase, coordinator.wifiPhase, coordinator.lastGeotagAt, coordinator.geotagsSent)
        _ = (environment.geotag.status, environment.geotag.placeName, environment.transfers.pendingCount, environment.cameras.cameras)
        _ = environment.autoSave.phase
        applySnapshot()
    }

    // MARK: Data source

    private func configureDataSource() {
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            self?.configure(cell, for: item)
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] view, _, indexPath in
            var content = UIListContentConfiguration.header()
            content.text = switch self?.dataSource.sectionIdentifier(for: indexPath.section) {
            case .camera: String(localized: "Camera")
            case .actions: String(localized: "Camera features")
            case .more: String(localized: "Computer modes")
            case .developer: String(localized: "Developer")
            case nil: nil
            }
            view.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: item)
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
    }

    private func applySnapshot() {
        let coordinator = environment.coordinator
        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        snapshot.appendSections([.camera])
        if let camera = coordinator.camera {
            var cameraItems: [Item] = [.camera]
            if StatusText.wifi(coordinator.wifiPhase) != nil { cameraItems.append(.wifiStatus) }
            snapshot.appendItems(cameraItems, toSection: .camera)
            snapshot.appendSections([.actions])
            var actions: [Item] = [.gallery, .remote]
            if camera.usesBluetooth { actions.append(.shutter) }
            actions += [.receive, .transfers]
            snapshot.appendItems(actions, toSection: .actions)
        } else {
            snapshot.appendItems([.pairPrompt], toSection: .camera)
            if environment.transfers.pendingCount > 0 {
                snapshot.appendSections([.actions])
                snapshot.appendItems([.transfers], toSection: .actions)
            }
        }
        snapshot.appendSections([.more])
        snapshot.appendItems([.autoSave], toSection: .more)
        if UserDefaults.standard.bool(forKey: "KokoDeveloperMode") || ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] != nil {
            snapshot.appendSections([.developer])
            snapshot.appendItems([.ptpProbe], toSection: .developer)
        }
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: dataSource.snapshot().numberOfItems > 0)
    }

    private func reconfigure(_ items: [Item]) {
        var snapshot = dataSource.snapshot()
        let present = items.filter { snapshot.indexOfItem($0) != nil }
        guard !present.isEmpty else { return }
        snapshot.reconfigureItems(present)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func configure(_ cell: UICollectionViewListCell, for item: Item) {
        let coordinator = environment.coordinator
        var content = UIListContentConfiguration.subtitleCell()
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 0
        content.imageProperties.tintColor = .tintColor
        cell.accessories = [.disclosureIndicator()]

        switch item {
        case .pairPrompt:
            content.image = UIImage(systemName: "camera.badge.ellipsis")
            content.text = String(localized: "Pair a camera")
            content.secondaryText = String(localized: "On the camera: Network/USB Setting › Bluetooth/Smartphone Setting › Pairing Registration.")
        case .camera:
            guard let camera = coordinator.camera else { break }
            content = UIListContentConfiguration.valueCell()
            content = UIListContentConfiguration.subtitleCell()
            // Model from PTP once known; before that the advertised name ("X-S20-1234") works.
            content.image = CameraGlyph.image(for: camera.model ?? camera.name)
            content.imageProperties.maximumSize = CGSize(width: 52, height: 36)
            content.imageProperties.reservedLayoutSize = CGSize(width: 52, height: 36)
            content.text = camera.name
            content.textProperties.font = .preferredFont(forTextStyle: .title3).withWeight(.semibold)
            var lines: [String] = []
            if camera.usesBluetooth {
                let (status, color) = StatusText.ble(coordinator.blePhase)
                lines.append(status)
                content.imageProperties.tintColor = color
                if coordinator.blePhase == .ready {
                    if environment.settings.geotaggingEnabled {
                        var line = StatusText.geotag(environment.geotag.status)
                        if let sent = StatusText.relative(coordinator.lastGeotagAt) {
                            line = String(localized: "Location sent \(sent)")
                        }
                        if let place = environment.geotag.placeName { line += " · \(place)" }
                        lines.append(line)
                    } else {
                        lines.append(String(localized: "Geotagging paused"))
                    }
                }
            } else {
                lines.append(String(localized: "Wi-Fi only: start “Wireless communication” on the camera"))
            }
            if let info = camera.info, let lens = info.lensName { lines.append(lens) }
            content.secondaryText = lines.joined(separator: "\n")
            cell.accessories = []
        case .wifiStatus:
            content.image = UIImage(systemName: "wifi")
            content.text = StatusText.wifi(coordinator.wifiPhase)
            if case .failed = coordinator.wifiPhase { content.imageProperties.tintColor = .systemRed }
            cell.accessories = coordinator.hasWiFiSession ? [.customView(configuration: disconnectAccessory())] : []
        case .gallery:
            content.image = UIImage(systemName: "photo.on.rectangle")
            content.text = String(localized: "Browse photos")
            content.secondaryText = String(localized: "View and download from the memory cards")
        case .remote:
            content.image = UIImage(systemName: "camera.viewfinder")
            content.text = String(localized: "Remote shooting")
            content.secondaryText = String(localized: "Live view, settings and capture over Wi-Fi")
        case .shutter:
            content.image = UIImage(systemName: "button.programmable")
            content.text = String(localized: "Bluetooth shutter")
            content.secondaryText = String(localized: "Fire the shutter without Wi-Fi")
        case .receive:
            content.image = UIImage(systemName: "square.and.arrow.down.on.square")
            content.text = String(localized: "Receive from camera")
            content.secondaryText = String(localized: "Images picked with the camera's “Transfer to smartphone”")
        case .transfers:
            content.image = UIImage(systemName: "arrow.down.circle")
            content.text = String(localized: "Transfers")
            let pending = environment.transfers.pendingCount
            content.secondaryText = pending > 0 ? String(localized: "\(pending) waiting") : String(localized: "No downloads in progress")
        case .autoSave:
            content.image = UIImage(systemName: "desktopcomputer")
            content.text = String(localized: "PC AutoSave & Tether")
            content.secondaryText = environment.autoSave.isRunning
                ? String(localized: "Listening for cameras")
                : String(localized: "Act as the camera's computer on this network")
        case .ptpProbe:
            content.image = UIImage(systemName: "network")
            content.text = String(localized: "PTP/IP connection test")
            content.secondaryText = String(localized: "Connect to a camera or vcam by IP address")
        }
        cell.contentConfiguration = content
    }

    private func disconnectAccessory() -> UICellAccessory.CustomViewConfiguration {
        let button = UIButton(configuration: .glass())
        button.configuration?.title = String(localized: "Disconnect")
        button.configuration?.buttonSize = .small
        button.addAction(UIAction { [weak self] _ in
            Task { await self?.environment.coordinator.closeWiFi(reason: "user") }
        }, for: .primaryActionTriggered)
        return .init(customView: button, placement: .trailing())
    }

    // MARK: Navigation

    override func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .camera, .wifiStatus, nil: false
        default: true
        }
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        let next: UIViewController? = switch item {
        case .pairPrompt: nil
        case .gallery: GalleryViewController(model: environment.makeGalleryModel(), environment: environment)
        case .remote: RemoteViewController(model: environment.makeRemoteModel())
        case .shutter: ShutterViewController(coordinator: environment.coordinator)
        case .receive: ReceiveViewController(environment: environment)
        case .transfers: TransfersViewController(environment: environment)
        case .autoSave: AutoSaveViewController(environment: environment)
        case .ptpProbe: PTPProbeViewController(probe: environment.ptpProbe)
        case .camera, .wifiStatus: nil
        }
        if item == .pairPrompt {
            showPairing()
        } else if let next {
            navigationController?.pushViewController(next, animated: true)
        }
    }

    private func showPairing() {
        let pairing = PairingViewController(model: environment.makePairingModel())
        let navigation = UINavigationController(rootViewController: pairing)
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(navigation, animated: true)
    }

    private func showSettings() {
        navigationController?.pushViewController(SettingsViewController(environment: environment), animated: true)
    }
}

extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: 0)
    }
}
