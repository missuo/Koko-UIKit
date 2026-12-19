import UIKit

/// Camera home. M0 placeholder: the camera card and feature entries arrive
/// with pairing in M1.
final class HomeViewController: UICollectionViewController {
    private enum Section: Int, CaseIterable {
        case camera, developer
    }

    private enum Item: Hashable {
        case noCamera
        case ptpProbe
    }

    private let environment: AppEnvironment
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!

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
        navigationController?.navigationBar.prefersLargeTitles = true
        configureDataSource()
        applySnapshot()
    }

    private func configureDataSource() {
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { cell, _, item in
            var content = UIListContentConfiguration.subtitleCell()
            switch item {
            case .noCamera:
                content.image = UIImage(systemName: "camera")
                content.text = String(localized: "No camera paired")
                content.secondaryText = String(localized: "Pairing arrives in the next milestone.")
                content.secondaryTextProperties.color = .secondaryLabel
                cell.accessories = []
            case .ptpProbe:
                content.image = UIImage(systemName: "network")
                content.text = String(localized: "PTP/IP connection test")
                content.secondaryText = String(localized: "Connect to a camera or vcam by IP address")
                content.secondaryTextProperties.color = .secondaryLabel
                cell.accessories = [.disclosureIndicator()]
            }
            cell.contentConfiguration = content
        }

        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { view, _, indexPath in
            var content = UIListContentConfiguration.header()
            content.text = switch Section(rawValue: indexPath.section) {
            case .camera: String(localized: "Camera")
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
        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        snapshot.appendSections(Section.allCases)
        snapshot.appendItems([.noCamera], toSection: .camera)
        snapshot.appendItems([.ptpProbe], toSection: .developer)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    override func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        dataSource.itemIdentifier(for: indexPath) == .ptpProbe
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard dataSource.itemIdentifier(for: indexPath) == .ptpProbe else { return }
        navigationController?.pushViewController(PTPProbeViewController(probe: environment.ptpProbe), animated: true)
    }
}
