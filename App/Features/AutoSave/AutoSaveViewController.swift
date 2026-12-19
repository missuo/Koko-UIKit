import FujiPTP
import KokoCore
import UIKit

/// PC AutoSave / wireless tether: Koko listens as the camera's computer.
final class AutoSaveViewController: UICollectionViewController {
    private enum Item: Hashable {
        case status
        case help
        case received(UUID)
    }

    private let environment: AppEnvironment
    private var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
    private var service: AutoSaveService { environment.autoSave }

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: .init(appearance: .insetGrouped)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "PC AutoSave")
        navigationItem.largeTitleDisplayMode = .never

        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            guard let self else { return }
            var content = UIListContentConfiguration.subtitleCell()
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 0
            cell.accessories = []
            switch item {
            case .status:
                content.image = UIImage(systemName: "desktopcomputer")
                switch service.phase {
                case .off:
                    content.text = String(localized: "Not listening")
                case .listening:
                    content.text = String(localized: "Listening on this Wi-Fi network…")
                    cell.accessories = [.customView(configuration: .init(customView: Self.spinner(), placement: .trailing()))]
                case .registered(let name):
                    content.text = String(localized: "Registered with \(name)")
                    content.secondaryText = String(localized: "Start PC AutoSave on the camera again to transfer.")
                case .connecting(let name):
                    content.text = String(localized: "Connecting to \(name)…")
                case .receiving(let name, let transport):
                    content.text = transport == .wirelessTether
                        ? String(localized: "Tethered to \(name)")
                        : String(localized: "Receiving from \(name)")
                    content.imageProperties.tintColor = .systemGreen
                case .failed(let message):
                    content.text = String(localized: "Problem")
                    content.secondaryText = message
                    content.imageProperties.tintColor = .systemRed
                }
                let toggle = UISwitch()
                toggle.isOn = service.isRunning
                toggle.addAction(UIAction { [weak self] action in
                    guard let self, let toggle = action.sender as? UISwitch else { return }
                    if toggle.isOn { service.start() } else { service.stop() }
                    UIApplication.shared.isIdleTimerDisabled = toggle.isOn
                }, for: .valueChanged)
                cell.accessories.append(.customView(configuration: .init(customView: toggle, placement: .trailing())))
            case .help:
                content.text = String(localized: "How to use")
                content.secondaryText = String(localized: "Put the phone and camera on the same Wi-Fi network. On the camera choose PC AutoSave (register Koko the first time) or Wireless tether shooting. Keep Koko open while it receives.")
            case .received(let id):
                guard let entry = service.received.first(where: { $0.id == id }) else { break }
                content.image = UIImage(systemName: "photo")
                content.text = entry.filename
                content.secondaryText = entry.at.formatted(date: .omitted, time: .standard)
            }
            cell.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: item)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    override func updateProperties() {
        super.updateProperties()
        var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
        snapshot.appendSections([0, 1])
        snapshot.appendItems([.status, .help], toSection: 0)
        snapshot.appendItems(service.received.map { .received($0.id) }, toSection: 1)
        snapshot.reconfigureItems([.status])
        _ = service.phase
        dataSource.apply(snapshot, animatingDifferences: true)
    }

    override func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool { false }

    private static func spinner() -> UIActivityIndicatorView {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        return spinner
    }
}
