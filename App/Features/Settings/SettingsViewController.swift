import KokoCore
import UIKit

/// Cameras, geotagging, downloads, Live Activity, logs and about.
final class SettingsViewController: UICollectionViewController {
    private enum Section: Int, CaseIterable {
        case cameras, geotag, downloads, general, support, developer
    }

    private enum Item: Hashable {
        case camera(UUID)
        case addCamera
        case geotagging, interval, accuracy, syncTime
        case destination, resized, includeRAW
        case deviceName, liveActivity
        case exportLogs, licenses, version
        case hostOverride, probe
    }

    private let environment: AppEnvironment
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private var settings: Settings { environment.settings }

    init(environment: AppEnvironment) {
        self.environment = environment
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.headerMode = .supplementary
        configuration.footerMode = .supplementary
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Settings")
        navigationItem.largeTitleDisplayMode = .never
        configureDataSource()
    }

    override func updateProperties() {
        super.updateProperties()
        _ = (environment.cameras.cameras, environment.cameras.activeCameraID)
        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        snapshot.appendSections(Section.allCases)
        snapshot.appendItems(environment.cameras.cameras.map { .camera($0.id) } + [.addCamera], toSection: .cameras)
        snapshot.appendItems([.geotagging, .interval, .accuracy, .syncTime], toSection: .geotag)
        snapshot.appendItems([.destination, .resized, .includeRAW], toSection: .downloads)
        snapshot.appendItems([.deviceName, .liveActivity], toSection: .general)
        snapshot.appendItems([.exportLogs, .licenses, .version], toSection: .support)
        snapshot.appendItems([.hostOverride, .probe], toSection: .developer)
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func configureDataSource() {
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            self?.configure(cell, item)
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { view, _, indexPath in
            var content = UIListContentConfiguration.header()
            content.text = switch Section(rawValue: indexPath.section) {
            case .cameras: String(localized: "Cameras")
            case .geotag: String(localized: "Geotagging")
            case .downloads: String(localized: "Downloads")
            case .general: String(localized: "General")
            case .support: String(localized: "Support")
            case .developer: String(localized: "Developer")
            case nil: nil
            }
            view.contentConfiguration = content
        }
        let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter
        ) { view, _, indexPath in
            var content = UIListContentConfiguration.footer()
            content.text = switch Section(rawValue: indexPath.section) {
            case .cameras: String(localized: "Koko keeps a Bluetooth link to the active camera and reconnects whenever it's turned on.")
            case .geotag: String(localized: "The camera asks for the location at the chosen interval. Fixes older or less accurate than the limits are not sent.")
            case .downloads: String(localized: "Photos keeps the original files, including the camera's own GPS data. RAW files are attached to their JPEG.")
            case .developer: String(localized: "Camera address for Wi-Fi sessions. Leave empty for the camera's 192.168.0.1.")
            default: nil
            }
            view.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: item)
        }
        dataSource.supplementaryViewProvider = { collectionView, kind, indexPath in
            kind == UICollectionView.elementKindSectionHeader
                ? collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
                : collectionView.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
        }
    }

    private func configure(_ cell: UICollectionViewListCell, _ item: Item) {
        var content = UIListContentConfiguration.valueCell()
        cell.accessories = []
        switch item {
        case .camera(let id):
            guard let camera = environment.cameras.camera(id) else { break }
            content = .subtitleCell()
            content.text = camera.name
            content.secondaryText = [
                camera.usesBluetooth ? String(localized: "Bluetooth") : String(localized: "Wi-Fi only"),
                camera.info?.firmware.map { String(localized: "Firmware \($0)") },
            ].compactMap { $0 }.joined(separator: " · ")
            content.secondaryTextProperties.color = .secondaryLabel
            content.image = UIImage(systemName: "camera")
            if environment.cameras.activeCameraID == id { cell.accessories.append(.checkmark()) }
            cell.accessories.append(.disclosureIndicator())
        case .addCamera:
            content = .cell()
            content.text = String(localized: "Add Camera…")
            content.textProperties.color = .tintColor
        case .geotagging:
            content.text = String(localized: "Send location to camera")
            cell.accessories = [toggle(settings.geotaggingEnabled) { [weak self] in
                self?.settings.geotaggingEnabled = $0
                self?.environment.coordinator.applySettings()
            }]
        case .interval:
            content.text = String(localized: "Update interval")
            content.secondaryText = String(localized: "\(settings.geotagInterval) s")
            cell.accessories = [menuButton(options: [5, 10, 30, 60, 120].map { seconds in
                (String(localized: "\(seconds) seconds"), settings.geotagInterval == seconds, { [weak self] in
                    self?.settings.geotagInterval = seconds
                    self?.environment.coordinator.applySettings()
                    self?.setNeedsUpdateProperties()
                })
            })]
        case .accuracy:
            content.text = String(localized: "Required accuracy")
            content.secondaryText = String(localized: "\(Int(settings.maximumAccuracy)) m")
            cell.accessories = [menuButton(options: [20.0, 50, 100, 500].map { metres in
                (String(localized: "Within \(Int(metres)) m"), settings.maximumAccuracy == metres, { [weak self] in
                    self?.settings.maximumAccuracy = metres
                    self?.setNeedsUpdateProperties()
                })
            })]
        case .syncTime:
            content.text = String(localized: "Set camera clock")
            cell.accessories = [toggle(settings.syncCameraTime) { [weak self] in
                self?.settings.syncCameraTime = $0
                self?.environment.coordinator.applySettings()
            }]
        case .destination:
            content.text = String(localized: "Save to")
            content.secondaryText = settings.downloadDestination == .photos ? String(localized: "Photos") : String(localized: "Files")
            cell.accessories = [menuButton(options: [
                (String(localized: "Photos"), settings.downloadDestination == .photos, { [weak self] in self?.settings.downloadDestination = .photos; self?.setNeedsUpdateProperties() }),
                (String(localized: "Files (Koko folder)"), settings.downloadDestination == .files, { [weak self] in self?.settings.downloadDestination = .files; self?.setNeedsUpdateProperties() }),
            ])]
        case .resized:
            content.text = String(localized: "Smartphone size (≈3 MP)")
            cell.accessories = [toggle(settings.downloadResized) { [weak self] in self?.settings.downloadResized = $0 }]
        case .includeRAW:
            content.text = String(localized: "Include RAW files")
            cell.accessories = [toggle(settings.includeRAW) { [weak self] in self?.settings.includeRAW = $0 }]
        case .deviceName:
            content.text = String(localized: "Name shown on camera")
            content.secondaryText = settings.deviceName
            cell.accessories = [.disclosureIndicator()]
        case .liveActivity:
            content.text = String(localized: "Live Activity")
            cell.accessories = [toggle(settings.liveActivityEnabled) { [weak self] in self?.settings.liveActivityEnabled = $0 }]
        case .exportLogs:
            content = .cell()
            content.text = String(localized: "Export Logs…")
            content.textProperties.color = .tintColor
        case .licenses:
            content = .cell()
            content.text = String(localized: "Open-Source Licenses")
            cell.accessories = [.disclosureIndicator()]
        case .version:
            let info = Bundle.main.infoDictionary
            content.text = String(localized: "Version")
            content.secondaryText = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        case .hostOverride:
            content.text = String(localized: "Camera address")
            content.secondaryText = settings.cameraHostOverride.isEmpty ? "192.168.0.1" : settings.cameraHostOverride
            cell.accessories = [.disclosureIndicator()]
        case .probe:
            content = .cell()
            content.text = String(localized: "PTP/IP Connection Test")
            cell.accessories = [.disclosureIndicator()]
        }
        cell.contentConfiguration = content
    }

    private func toggle(_ isOn: Bool, _ changed: @escaping (Bool) -> Void) -> UICellAccessory {
        let control = UISwitch()
        control.isOn = isOn
        control.addAction(UIAction { action in
            if let toggle = action.sender as? UISwitch { changed(toggle.isOn) }
        }, for: .valueChanged)
        return .customView(configuration: .init(customView: control, placement: .trailing()))
    }

    private func menuButton(options: [(String, Bool, () -> Void)]) -> UICellAccessory {
        let button = UIButton(configuration: .plain())
        button.configuration?.image = UIImage(systemName: "chevron.up.chevron.down")
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(children: options.map { title, selected, action in
            UIAction(title: title, state: selected ? .on : .off) { _ in action() }
        })
        return .customView(configuration: .init(customView: button, placement: .trailing()))
    }

    override func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .camera, .addCamera, .deviceName, .exportLogs, .licenses, .hostOverride, .probe: true
        default: false
        }
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case .camera(let id):
            navigationController?.pushViewController(CameraDetailViewController(environment: environment, cameraID: id), animated: true)
        case .addCamera:
            let navigation = UINavigationController(rootViewController: PairingViewController(model: environment.makePairingModel()))
            navigation.sheetPresentationController?.detents = [.medium(), .large()]
            present(navigation, animated: true)
        case .deviceName:
            askText(title: String(localized: "Name shown on camera"), value: settings.deviceName) { [weak self] in
                if !$0.isEmpty { self?.settings.deviceName = $0 }
            }
        case .hostOverride:
            askText(title: String(localized: "Camera address"), value: settings.cameraHostOverride, placeholder: "192.168.0.1") { [weak self] in
                self?.settings.cameraHostOverride = $0
            }
        case .exportLogs:
            let urls = Log.fileURLs
            guard !urls.isEmpty else { return presentError(String(localized: "No logs yet.")) }
            let share = UIActivityViewController(activityItems: urls, applicationActivities: nil)
            share.popoverPresentationController?.sourceView = collectionView.cellForItem(at: indexPath)
            present(share, animated: true)
        case .licenses:
            navigationController?.pushViewController(LicensesViewController(), animated: true)
        case .probe:
            navigationController?.pushViewController(PTPProbeViewController(probe: environment.ptpProbe), animated: true)
        default:
            break
        }
    }

    private func askText(title: String, value: String, placeholder: String? = nil, _ done: @escaping (String) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        alert.addTextField {
            $0.text = value
            $0.placeholder = placeholder
            $0.clearButtonMode = .whileEditing
            $0.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self, weak alert] _ in
            done((alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces))
            self?.setNeedsUpdateProperties()
        })
        present(alert, animated: true)
    }
}

/// One paired camera: details, make active, rename, forget.
final class CameraDetailViewController: UICollectionViewController {
    private let environment: AppEnvironment
    private let cameraID: UUID
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!

    init(environment: AppEnvironment, cameraID: UUID) {
        self.environment = environment
        self.cameraID = cameraID
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: .init(appearance: .insetGrouped)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var camera: PairedCamera? { environment.cameras.camera(cameraID) }

    private var rows: [(String, String?)] {
        guard let camera else { return [] }
        return [
            (String(localized: "Name"), camera.name),
            (String(localized: "Model"), camera.model ?? camera.info?.name),
            (String(localized: "Connection"), camera.pairing.map { $0.variant == .secure ? String(localized: "Bluetooth (secure)") : String(localized: "Bluetooth (legacy)") } ?? String(localized: "Wi-Fi only")),
            (String(localized: "Firmware"), camera.info?.firmware),
            (String(localized: "Lens"), camera.info?.lensName),
            (String(localized: "Camera network"), camera.wifi?.ssid),
            (String(localized: "Last connected"), camera.lastConnectedAt?.formatted(date: .abbreviated, time: .shortened)),
        ].filter { $0.1 != nil }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, key in
            guard let self else { return }
            var content = UIListContentConfiguration.valueCell()
            switch key {
            case "active":
                content = .cell()
                let active = environment.cameras.activeCameraID == cameraID
                content.text = active ? String(localized: "Active camera") : String(localized: "Make Active")
                content.textProperties.color = active ? .secondaryLabel : .tintColor
            case "rename":
                content = .cell()
                content.text = String(localized: "Rename…")
                content.textProperties.color = .tintColor
            case "forget":
                content = .cell()
                content.text = String(localized: "Forget This Camera")
                content.textProperties.color = .systemRed
            default:
                let row = rows.first { $0.0 == key }
                content.text = row?.0
                content.secondaryText = row?.1
            }
            cell.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, key in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: key)
        }
    }

    override func updateProperties() {
        super.updateProperties()
        title = camera?.name
        _ = (environment.cameras.cameras, environment.cameras.activeCameraID)
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0, 1, 2])
        snapshot.appendItems(rows.map(\.0), toSection: 0)
        snapshot.appendItems(["active", "rename"], toSection: 1)
        snapshot.appendItems(["forget"], toSection: 2)
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    override func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        indexPath.section > 0
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let camera else { return }
        switch dataSource.itemIdentifier(for: indexPath) {
        case "active":
            environment.activate(camera)
        case "rename":
            let alert = UIAlertController(title: String(localized: "Rename"), message: nil, preferredStyle: .alert)
            alert.addTextField { $0.text = camera.name }
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
            alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self, weak alert] _ in
                guard let self, let name = alert?.textFields?.first?.text, !name.isEmpty else { return }
                environment.cameras.update(cameraID) { $0.name = name }
            })
            present(alert, animated: true)
        case "forget":
            let alert = UIAlertController(
                title: String(localized: "Forget \(camera.name)?"),
                message: String(localized: "To pair again later, also remove Koko from the camera's pairing list and forget the camera in iOS Settings › Bluetooth."),
                preferredStyle: .actionSheet
            )
            alert.addAction(UIAlertAction(title: String(localized: "Forget"), style: .destructive) { [weak self] _ in
                self?.environment.forget(camera)
                self?.navigationController?.popViewController(animated: true)
            })
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
            alert.popoverPresentationController?.sourceView = collectionView.cellForItem(at: indexPath)
            present(alert, animated: true)
        default:
            break
        }
    }
}

/// Bundled NOTICE text.
final class LicensesViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Licenses")
        navigationItem.largeTitleDisplayMode = .never
        let textView = UITextView(frame: view.bounds)
        textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 16, right: 12)
        let url = Bundle.main.url(forResource: "NOTICE", withExtension: nil)
        textView.text = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "NOTICE missing"
        view.addSubview(textView)
    }
}
