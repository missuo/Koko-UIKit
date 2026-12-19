import FujiPTP
import KokoCore
import UIKit

/// The camera's photos as a grid. Thumbnails load as cells appear and are
/// dropped from the queue when cells scroll away.
final class GalleryViewController: UIViewController, UICollectionViewDelegate {
    private let model: GalleryModel
    private let environment: AppEnvironment
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, UInt32>!
    private let statusView = UIContentUnavailableView(configuration: .loading())
    private var lastRevision = -1
    private lazy var selectButton = UIBarButtonItem(title: String(localized: "Select"), primaryAction: UIAction { [weak self] _ in
        self?.toggleSelecting()
    })
    private lazy var cardButton = UIBarButtonItem(image: UIImage(systemName: "sdcard"), menu: nil)
    private lazy var downloadButton = UIBarButtonItem(title: String(localized: "Download"), primaryAction: UIAction { [weak self] _ in
        self?.downloadSelection()
    })
    private lazy var selectNewButton = UIBarButtonItem(title: String(localized: "Select New"), primaryAction: UIAction { [weak self] _ in
        self?.selectNotImported()
    })

    init(model: GalleryModel, environment: AppEnvironment) {
        self.model = model
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Photos")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemBackground

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: Self.layout())
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.delegate = self
        collectionView.allowsMultipleSelectionDuringEditing = true
        view.addSubview(collectionView)

        statusView.frame = view.bounds
        statusView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(statusView)

        let cell = UICollectionView.CellRegistration<GalleryCell, UInt32> { [weak self] cell, _, handle in
            guard let self else { return }
            cell.configure(
                thumbnail: model.thumbnails[handle],
                info: model.infos[handle],
                imported: model.isImported(handle),
                queued: model.isQueued(handle)
            )
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, handle in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: handle)
        }
        model.onItemsLoaded = { [weak self] handles in self?.apply(handles) }
        navigationItem.rightBarButtonItems = [selectButton, cardButton]
        toolbarItems = [selectNewButton, .flexibleSpace(), downloadButton]

        Task { await model.open() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent { model.close() }
    }

    override func updateProperties() {
        super.updateProperties()
        switch model.phase {
        case .idle, .connecting:
            var config = UIContentUnavailableConfiguration.loading()
            config.text = StatusText.wifi(environment.coordinator.wifiPhase) ?? String(localized: "Connecting…")
            statusView.configuration = config
            statusView.isHidden = false
        case .loading:
            var config = UIContentUnavailableConfiguration.loading()
            config.text = String(localized: "Reading the memory card…")
            statusView.configuration = config
            statusView.isHidden = false
        case .loaded:
            if model.handles.isEmpty {
                var config = UIContentUnavailableConfiguration.empty()
                config.image = UIImage(systemName: "photo")
                config.text = String(localized: "No photos on this card")
                statusView.configuration = config
                statusView.isHidden = false
            } else {
                statusView.isHidden = true
            }
        case .failed(let message):
            var config = UIContentUnavailableConfiguration.empty()
            config.image = UIImage(systemName: "wifi.exclamationmark")
            config.text = String(localized: "Can't reach the camera")
            config.secondaryText = message
            var retry = UIButton.Configuration.prominentGlass()
            retry.title = String(localized: "Try Again")
            config.button = retry
            config.buttonProperties.primaryAction = UIAction { [weak self] _ in
                guard let self else { return }
                model.close()
                Task { await self.model.open() }
            }
            statusView.configuration = config
            statusView.isHidden = false
        }

        // Thumbnails / infos arrived: refresh visible cells only.
        if model.revision != lastRevision {
            lastRevision = model.revision
            reconfigureVisible()
        }
        _ = environment.transfers.jobs.count

        cardButton.isHidden = model.storages.count < 2
        cardButton.menu = UIMenu(title: String(localized: "Memory card"), children: model.storages.map { storage in
            UIAction(title: storage.name.isEmpty ? String(localized: "Slot \(storage.id)") : storage.name,
                     subtitle: String(localized: "\(storage.objectCount) items"),
                     state: storage.id == model.currentStorageID ? .on : .off) { [weak self] _ in
                Task { await self?.model.switchStorage(to: storage.id) }
            }
        })
        updateToolbar()
    }

    private func apply(_ handles: [UInt32]) {
        var snapshot = NSDiffableDataSourceSnapshot<Int, UInt32>()
        snapshot.appendSections([0])
        snapshot.appendItems(handles)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func reconfigureVisible() {
        var snapshot = dataSource.snapshot()
        let visible = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        guard !visible.isEmpty else { return }
        snapshot.reconfigureItems(visible)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private static func layout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { _, environment in
            let width = environment.container.effectiveContentSize.width
            let columns = max(3, Int(width / 120))
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1 / CGFloat(columns)), heightDimension: .fractionalHeight(1)))
            item.contentInsets = .init(top: 1, leading: 1, bottom: 1, trailing: 1)
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .fractionalWidth(1 / CGFloat(columns))),
                repeatingSubitem: item, count: columns
            )
            return NSCollectionLayoutSection(group: group)
        }
    }

    // MARK: Selection

    private func toggleSelecting() {
        setEditing(!isEditing, animated: true)
    }

    override func setEditing(_ editing: Bool, animated: Bool) {
        super.setEditing(editing, animated: animated)
        collectionView.isEditing = editing
        selectButton.title = editing ? String(localized: "Done") : String(localized: "Select")
        navigationController?.setToolbarHidden(!editing, animated: animated)
        if !editing {
            collectionView.indexPathsForSelectedItems?.forEach { collectionView.deselectItem(at: $0, animated: false) }
        }
        updateToolbar()
    }

    private func updateToolbar() {
        let count = collectionView?.indexPathsForSelectedItems?.count ?? 0
        downloadButton.isEnabled = count > 0
        downloadButton.title = count > 0 ? String(localized: "Download \(count)") : String(localized: "Download")
    }

    private func selectNotImported() {
        for (index, handle) in dataSource.snapshot().itemIdentifiers.enumerated() where !model.isImported(handle) {
            collectionView.selectItem(at: IndexPath(item: index, section: 0), animated: false, scrollPosition: [])
        }
        updateToolbar()
    }

    private func downloadSelection() {
        let handles = (collectionView.indexPathsForSelectedItems ?? []).compactMap { dataSource.itemIdentifier(for: $0) }
        guard !handles.isEmpty else { return }
        Task {
            await model.download(handles)
            setEditing(false, animated: true)
        }
    }

    // MARK: UICollectionViewDelegate

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let handle = dataSource.itemIdentifier(for: indexPath) { model.want(handle) }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let handle = dataSource.itemIdentifier(for: indexPath) { model.unwant(handle) }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        if isEditing {
            updateToolbar()
            return
        }
        collectionView.deselectItem(at: indexPath, animated: false)
        let handles = dataSource.snapshot().itemIdentifiers
        let viewer = PhotoViewerViewController(model: model, handles: handles, startIndex: indexPath.item)
        navigationController?.pushViewController(viewer, animated: true)
    }

    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        updateToolbar()
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        let handles = indexPaths.compactMap { dataSource.itemIdentifier(for: $0) }
        guard !handles.isEmpty else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Download"), image: UIImage(systemName: "arrow.down.circle")) { _ in
                    Task { await self?.model.download(handles) }
                },
            ])
        })
    }
}

/// Grid cell: thumbnail plus small badges (video, RAW, imported, queued).
final class GalleryCell: UICollectionViewCell {
    private let imageView = UIImageView()
    private let badges = UIStackView()
    private let checkmark = UIImageView(image: UIImage(systemName: "checkmark.circle.fill"))

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemBackground
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.frame = contentView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(imageView)

        badges.axis = .horizontal
        badges.spacing = 4
        badges.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(badges)

        checkmark.tintColor = .tintColor
        checkmark.backgroundColor = .white
        checkmark.layer.cornerRadius = 11
        checkmark.clipsToBounds = true
        checkmark.translatesAutoresizingMaskIntoConstraints = false
        checkmark.isHidden = true
        contentView.addSubview(checkmark)

        NSLayoutConstraint.activate([
            badges.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            badges.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            checkmark.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
            checkmark.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            checkmark.widthAnchor.constraint(equalToConstant: 22),
            checkmark.heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isSelected: Bool {
        didSet { updateSelection() }
    }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        updateSelection(editing: state.isEditing)
    }

    private func updateSelection(editing: Bool? = nil) {
        let editing = editing ?? configurationState.isEditing
        checkmark.isHidden = !(editing && isSelected)
        imageView.alpha = editing && isSelected ? 0.7 : 1
    }

    func configure(thumbnail: Data?, info: PTPObjectInfo?, imported: Bool, queued: Bool) {
        if let thumbnail, let image = UIImage(data: thumbnail) {
            imageView.image = Self.oriented(image, info?.orientation ?? 1)
            imageView.contentMode = .scaleAspectFill
        } else {
            // No thumbnail (yet, or the camera has none for this file).
            imageView.image = UIImage(systemName: info?.isVideo == true ? "video" : "photo")
            imageView.tintColor = .tertiaryLabel
            imageView.contentMode = .center
        }
        badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let info {
            if info.isVideo { badges.addArrangedSubview(Self.badge("video.fill")) }
            if info.isRAW { badges.addArrangedSubview(Self.label("RAW")) }
            accessibilityLabel = info.filename
        }
        if imported { badges.addArrangedSubview(Self.badge("checkmark.icloud.fill")) }
        else if queued { badges.addArrangedSubview(Self.badge("arrow.down.circle.fill")) }
    }

    private static func oriented(_ image: UIImage, _ orientation: Int) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let mapped: UIImage.Orientation = switch orientation {
        case 3: .down
        case 6: .right
        case 8: .left
        default: .up
        }
        return mapped == .up ? image : UIImage(cgImage: cg, scale: image.scale, orientation: mapped)
    }

    private static func badge(_ symbol: String) -> UIView {
        let view = UIImageView(image: UIImage(systemName: symbol))
        view.tintColor = .white
        view.preferredSymbolConfiguration = .init(pointSize: 12, weight: .semibold)
        view.layer.shadowOpacity = 0.6
        view.layer.shadowRadius = 2
        view.layer.shadowOffset = .zero
        return view
    }

    private static func label(_ text: String) -> UIView {
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 10, weight: .bold)
        label.textColor = .white
        label.layer.shadowOpacity = 0.6
        label.layer.shadowRadius = 2
        label.layer.shadowOffset = .zero
        return label
    }
}
