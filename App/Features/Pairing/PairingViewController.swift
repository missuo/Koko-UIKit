import FujiBLE
import KokoCore
import UIKit

/// Sheet: nearby cameras → handshake progress → done.
final class PairingViewController: UICollectionViewController {
    private enum Section { case status, cameras, other }
    private enum Item: Hashable {
        case status
        case camera(UUID)
        case wifiOnly
    }

    private let model: PairingModel
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!

    init(model: PairingModel) {
        self.model = model
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.headerMode = .supplementary
        configuration.footerMode = .supplementary
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Add Camera")
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        configureDataSource()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        model.startScanning()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model.cancel()
    }

    override func updateProperties() {
        super.updateProperties()
        _ = (model.phase, model.cameras)
        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        snapshot.appendSections([.status, .cameras, .other])
        snapshot.appendItems([.status], toSection: .status)
        if model.phase == .scanning {
            snapshot.appendItems(model.cameras.map { .camera($0.id) }, toSection: .cameras)
        }
        snapshot.appendItems([.wifiOnly], toSection: .other)
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: true)

        if case .paired = model.phase {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.2))
                self?.dismiss(animated: true)
            }
        }
    }

    private func configureDataSource() {
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            guard let self else { return }
            var content = UIListContentConfiguration.subtitleCell()
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 0
            cell.accessories = []
            switch item {
            case .status:
                switch model.phase {
                case .idle, .scanning:
                    content.text = model.cameras.isEmpty ? String(localized: "Looking for cameras…") : String(localized: "Choose your camera")
                    content.secondaryText = String(localized: "Put the camera in pairing mode: MENU › Network/USB Setting › Bluetooth/Smartphone Setting › Pairing Registration.")
                    cell.accessories = [.customView(configuration: .init(customView: Self.spinner(), placement: .trailing()))]
                case .connecting(let name):
                    content.text = String(localized: "Connecting to \(name)…")
                    cell.accessories = [.customView(configuration: .init(customView: Self.spinner(), placement: .trailing()))]
                case .handshaking(let step):
                    content.text = StatusText.handshake(step)
                    content.secondaryText = step == .bonding
                        ? String(localized: "Tap “Pair” when iOS asks, then confirm on the camera if it asks too.")
                        : String(localized: "Keep the camera close and awake.")
                    cell.accessories = [.customView(configuration: .init(customView: Self.spinner(), placement: .trailing()))]
                case .paired(let camera):
                    content.image = UIImage(systemName: "checkmark.circle.fill")
                    content.imageProperties.tintColor = .systemGreen
                    content.text = String(localized: "\(camera.name) is paired")
                    content.secondaryText = String(localized: "Koko will reconnect whenever the camera is on.")
                case .failed(let message):
                    content.image = UIImage(systemName: "exclamationmark.triangle.fill")
                    content.imageProperties.tintColor = .systemOrange
                    content.text = String(localized: "Pairing failed")
                    content.secondaryText = message
                    cell.accessories = [.customView(configuration: .init(customView: retryButton(), placement: .trailing()))]
                }
            case .camera(let id):
                guard let camera = model.cameras.first(where: { $0.id == id }) else { break }
                content.image = UIImage(systemName: "camera")
                content.text = camera.name
                let kind = camera.advertisement.variant == .secure ? String(localized: "Bluetooth pairing") : String(localized: "Legacy pairing")
                content.secondaryText = "\(kind) · \(camera.rssi) dBm"
                cell.accessories = [.disclosureIndicator()]
            case .wifiOnly:
                content.image = UIImage(systemName: "wifi")
                content.text = String(localized: "Use without Bluetooth")
                content.secondaryText = String(localized: "For older cameras: connect through the camera's own Wi-Fi menu.")
                cell.accessories = [.disclosureIndicator()]
            }
            cell.contentConfiguration = content
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] view, _, indexPath in
            var content = UIListContentConfiguration.header()
            content.text = self?.dataSource.sectionIdentifier(for: indexPath.section) == .cameras
                && !(self?.model.cameras.isEmpty ?? true) ? String(localized: "Nearby") : nil
            view.contentConfiguration = content
        }
        let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter
        ) { view, _, _ in
            view.contentConfiguration = UIListContentConfiguration.footer()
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

    private static func spinner() -> UIActivityIndicatorView {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        return spinner
    }

    private func retryButton() -> UIButton {
        let button = UIButton(configuration: .glass())
        button.configuration?.title = String(localized: "Retry")
        button.addAction(UIAction { [weak self] _ in
            self?.model.cancel()
            self?.model.startScanning()
        }, for: .primaryActionTriggered)
        return button
    }

    override func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        dataSource.itemIdentifier(for: indexPath) != .status
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case .camera(let id):
            if let camera = model.cameras.first(where: { $0.id == id }) { model.pair(camera) }
        case .wifiOnly:
            askForWiFiOnlyCamera()
        default:
            break
        }
    }

    private func askForWiFiOnlyCamera() {
        let alert = UIAlertController(
            title: String(localized: "Camera without Bluetooth"),
            message: String(localized: "Enter the network the camera creates (shown on the camera when you start Wireless communication). Leave it empty to join it yourself in Settings › Wi-Fi."),
            preferredStyle: .alert
        )
        alert.addTextField { $0.placeholder = String(localized: "Name (e.g. X-T2)") }
        alert.addTextField {
            $0.placeholder = String(localized: "Network (FUJIFILM-…)")
            $0.autocapitalizationType = .allCharacters
            $0.autocorrectionType = .no
        }
        alert.addTextField {
            $0.placeholder = String(localized: "Password (if any)")
            $0.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Add"), style: .default) { [weak self, weak alert] _ in
            guard let self, let fields = alert?.textFields else { return }
            _ = model.addWiFiOnlyCamera(name: fields[0].text ?? "", ssid: fields[1].text, password: fields[2].text)
            dismiss(animated: true)
        })
        present(alert, animated: true)
    }
}
