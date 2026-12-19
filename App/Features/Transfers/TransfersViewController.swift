import KokoCore
import UIKit

/// The download queue with per-file progress.
final class TransfersViewController: UICollectionViewController {
    private let environment: AppEnvironment
    private var dataSource: UICollectionViewDiffableDataSource<Int, UUID>!
    private let emptyView = UIContentUnavailableView(configuration: .empty())

    private var transfers: TransferManager { environment.transfers }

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
        title = String(localized: "Transfers")
        navigationItem.largeTitleDisplayMode = .never

        var empty = UIContentUnavailableConfiguration.empty()
        empty.image = UIImage(systemName: "arrow.down.circle")
        empty.text = String(localized: "No transfers")
        empty.secondaryText = String(localized: "Pick photos in Browse Photos, or send them from the camera.")
        emptyView.configuration = empty
        collectionView.backgroundView = emptyView

        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, UUID> { [weak self] cell, _, id in
            guard let self, let job = transfers.jobs.first(where: { $0.id == id }) else { return }
            var content = UIListContentConfiguration.subtitleCell()
            content.text = job.info.filename
            content.secondaryTextProperties.color = .secondaryLabel
            content.image = UIImage(systemName: job.info.isVideo ? "video" : job.info.isRAW ? "camera.aperture" : "photo")
            var accessories: [UICellAccessory] = []
            switch job.state {
            case .queued:
                content.secondaryText = "\(job.cameraName) · \(StatusText.bytes(job.info.size)) · " + String(localized: "Waiting")
            case .downloading(let fraction):
                content.secondaryText = String(localized: "Downloading \(Int(fraction * 100))%")
                let progress = UIProgressView(progressViewStyle: .default)
                progress.progress = Float(fraction)
                progress.widthAnchor.constraint(equalToConstant: 80).isActive = true
                accessories.append(.customView(configuration: .init(customView: progress, placement: .trailing())))
            case .saving:
                content.secondaryText = String(localized: "Saving…")
            case .completed:
                content.secondaryText = String(localized: "Saved")
                content.imageProperties.tintColor = .systemGreen
            case .skipped:
                content.secondaryText = String(localized: "Already downloaded")
            case .failed(let message):
                content.secondaryText = message
                content.secondaryTextProperties.color = .systemRed
                content.secondaryTextProperties.numberOfLines = 0
            case .cancelled:
                content.secondaryText = String(localized: "Cancelled")
            }
            cell.contentConfiguration = content
            cell.accessories = accessories
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] view, _, _ in
            guard let self else { return }
            var content = UIListContentConfiguration.prominentInsetGroupedHeader()
            if let error = transfers.lastError {
                content.text = error
                content.textProperties.color = .systemRed
            } else if transfers.batchTotal > 0 {
                content.text = String(localized: "\(transfers.batchCompleted) of \(transfers.batchTotal) done")
            } else {
                content.text = nil
            }
            view.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, id in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
    }

    override func updateProperties() {
        super.updateProperties()
        let jobs = transfers.jobs
        _ = (transfers.batchCompleted, transfers.batchTotal, transfers.lastError, transfers.isRunning)
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        snapshot.appendItems(jobs.reversed().map(\.id))
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: true)
        emptyView.isHidden = !jobs.isEmpty

        var items: [UIMenuElement] = []
        if transfers.pendingCount > 0 && !transfers.isRunning {
            items.append(UIAction(title: String(localized: "Resume"), image: UIImage(systemName: "play")) { [weak self] _ in self?.transfers.start() })
        }
        if transfers.pendingCount > 0 {
            items.append(UIAction(title: String(localized: "Cancel All"), image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in self?.transfers.cancelAll() })
        }
        if jobs.contains(where: { if case .failed = $0.state { true } else { $0.state == .cancelled } }) {
            items.append(UIAction(title: String(localized: "Retry Failed"), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in self?.transfers.retryFailed() })
        }
        if jobs.contains(where: \.state.isFinished) {
            items.append(UIAction(title: String(localized: "Clear Finished"), image: UIImage(systemName: "trash")) { [weak self] _ in self?.transfers.clearFinished() })
        }
        navigationItem.rightBarButtonItem = items.isEmpty ? nil : UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: items))
    }

    override func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool { false }

    override func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard let id = indexPaths.first.flatMap({ dataSource.itemIdentifier(for: $0) }),
              let job = transfers.jobs.first(where: { $0.id == id }), !job.state.isFinished else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [UIAction(title: String(localized: "Cancel"), attributes: .destructive) { _ in self?.transfers.cancel(id) }])
        })
    }
}
