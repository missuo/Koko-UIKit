import FujiPTP
import KokoCore
import UIKit

/// The camera's photos as a grid grouped by day. The last listing shows at
/// once from cache; thumbnails load as cells appear.
final class GalleryViewController: UIViewController, UICollectionViewDelegate {
    private let model: GalleryModel
    private let environment: AppEnvironment
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<String, UInt32>!
    private let statusView = UIContentUnavailableView(configuration: .loading())
    private var lastRevision = -1
    private var lastFinishedJobs = -1

    private lazy var selectButton = UIBarButtonItem(title: String(localized: "Select"), primaryAction: UIAction { [weak self] _ in
        self?.setEditing(!(self?.isEditing ?? false), animated: true)
    })
    private lazy var cardButton = UIBarButtonItem(image: UIImage(systemName: "sdcard"), menu: nil)
    private lazy var filterControl: UISegmentedControl = {
        let control = UISegmentedControl(items: [String(localized: "All"), String(localized: "New")])
        control.selectedSegmentIndex = 0
        control.addAction(UIAction { [weak self] action in
            guard let control = action.sender as? UISegmentedControl else { return }
            self?.model.filter = control.selectedSegmentIndex == 1 ? .new : .all
        }, for: .valueChanged)
        return control
    }()
    private lazy var downloadNewButton = UIBarButtonItem(title: String(localized: "Download New"), primaryAction: UIAction { [weak self] _ in
        self?.downloadAllNew()
    })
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
        let header = UICollectionView.SupplementaryRegistration<GalleryHeaderView>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] view, _, indexPath in
            guard let self, let section = dataSource.sectionIdentifier(for: indexPath.section),
                  let info = model.sections.first(where: { $0.id == section }) else { return }
            view.configure(title: Self.title(for: info), count: info.handles.count) { [weak self] in
                self?.selectSection(indexPath.section)
            }
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, handle in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: handle)
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
        model.onItemsLoaded = { [weak self] sections in self?.apply(sections) }
        navigationItem.rightBarButtonItems = [selectButton, cardButton]
        navigationItem.titleView = filterControl
        toolbarItems = [selectNewButton, .flexibleSpace(), downloadButton]

        Task { await model.open() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !isEditing { navigationController?.setToolbarHidden(true, animated: false) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent { model.close() }
    }

    override func updateProperties() {
        super.updateProperties()
        let hasItems = !model.handles.isEmpty
        switch model.phase {
        case .idle, .connecting, .loading:
            // One place only: in the middle while the grid is empty, in the
            // subtitle once cached photos are on screen.
            let text = if case .loading = model.phase {
                String(localized: "Reading the memory card…")
            } else {
                StatusText.wifi(environment.coordinator.wifiPhase) ?? String(localized: "Connecting…")
            }
            navigationItem.subtitle = hasItems ? text : nil
            showStatus(hasItems ? nil : loading(text))
        case .loaded:
            if model.pendingInfoCount > 0 {
                navigationItem.subtitle = String(localized: "Sorting by day… \(model.pendingInfoCount) left")
            } else {
                navigationItem.subtitle = String(localized: "\(model.handles.count) items · \(model.newCount) new")
            }
            if !hasItems {
                var config = UIContentUnavailableConfiguration.empty()
                config.image = UIImage(systemName: "photo")
                config.text = String(localized: "No photos on this card")
                showStatus(config)
            } else if model.filter == .new && model.sections.isEmpty {
                var config = UIContentUnavailableConfiguration.empty()
                config.image = UIImage(systemName: "checkmark.circle")
                config.text = String(localized: "Everything is downloaded")
                showStatus(config)
            } else {
                showStatus(nil)
            }
        case .failed(let message):
            navigationItem.subtitle = hasItems ? String(localized: "Offline – showing the last listing") : nil
            if hasItems {
                showStatus(nil)
            } else {
                var config = UIContentUnavailableConfiguration.empty()
                config.image = UIImage(systemName: "wifi.exclamationmark")
                config.text = String(localized: "Can't reach the camera")
                config.secondaryText = message
                var retry = UIButton.Configuration.prominentGlass()
                retry.title = String(localized: "Try Again")
                config.button = retry
                config.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.reconnect() }
                showStatus(config)
            }
            if hasItems, presentedViewController == nil, isViewLoaded, view.window != nil {
                navigationItem.subtitle = String(localized: "Offline – tap ↻ to reconnect")
            }
        }

        // Thumbnails / infos arrived: refresh visible cells only.
        if model.revision != lastRevision {
            lastRevision = model.revision
            reconfigureVisible()
        }
        // Downloads finishing change the badges and the "new" count.
        let finished = environment.transfers.jobs.filter(\.state.isFinished).count
        if finished != lastFinishedJobs {
            if lastFinishedJobs >= 0 { model.refreshStatus() }
            lastFinishedJobs = finished
        }

        cardButton.isHidden = model.storages.count < 2
        cardButton.menu = UIMenu(title: String(localized: "Memory card"), children: model.storages.map { storage in
            UIAction(title: storage.name.isEmpty ? String(localized: "Slot \(storage.id)") : storage.name,
                     subtitle: String(localized: "\(storage.objectCount) items"),
                     state: storage.id == model.currentStorageID ? .on : .off) { [weak self] _ in
                Task { await self?.model.switchStorage(to: storage.id) }
            }
        })
        var left: [UIBarButtonItem] = []
        if model.isConnected && model.newCount > 0 && !isEditing {
            downloadNewButton.title = String(localized: "Download \(model.newCount) New")
            left.append(downloadNewButton)
        }
        if case .failed = model.phase, hasItems {
            left.append(UIBarButtonItem(image: UIImage(systemName: "arrow.clockwise"), primaryAction: UIAction { [weak self] _ in self?.reconnect() }))
        }
        navigationItem.leftItemsSupplementBackButton = true
        navigationItem.leftBarButtonItems = left
        updateToolbar()
    }

    private func loading(_ text: String?) -> UIContentUnavailableConfiguration {
        var config = UIContentUnavailableConfiguration.loading()
        config.text = text
        return config
    }

    private func showStatus(_ configuration: UIContentUnavailableConfiguration?) {
        if let configuration { statusView.configuration = configuration }
        statusView.isHidden = configuration == nil
    }

    private func reconnect() {
        model.close()
        Task { await model.open() }
    }

    private func apply(_ sections: [GallerySection]) {
        var snapshot = NSDiffableDataSourceSnapshot<String, UInt32>()
        for section in sections {
            snapshot.appendSections([section.id])
            snapshot.appendItems(section.handles, toSection: section.id)
        }
        // Headers show counts; reload them when membership changes.
        snapshot.reloadSections(snapshot.sectionIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func reconfigureVisible() {
        var snapshot = dataSource.snapshot()
        let visible = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        guard !visible.isEmpty else { return }
        snapshot.reconfigureItems(visible)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    static func title(for section: GallerySection) -> String {
        switch section.id {
        case "unknown": return String(localized: "Loading dates…")
        case "undated": return String(localized: "No date")
        default:
            guard let date = section.date else { return section.id }
            let calendar = Calendar.current
            if calendar.isDateInToday(date) { return String(localized: "Today") }
            if calendar.isDateInYesterday(date) { return String(localized: "Yesterday") }
            let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: .now)
            return date.formatted(sameYear ? .dateTime.weekday(.wide).month(.wide).day() : .dateTime.year().month(.wide).day())
        }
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
            let section = NSCollectionLayoutSection(group: group)
            let header = NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44)),
                elementKind: UICollectionView.elementKindSectionHeader, alignment: .top
            )
            header.pinToVisibleBounds = true
            section.boundarySupplementaryItems = [header]
            return section
        }
    }

    // MARK: Selection

    override func setEditing(_ editing: Bool, animated: Bool) {
        super.setEditing(editing, animated: animated)
        collectionView.isEditing = editing
        selectButton.title = editing ? String(localized: "Done") : String(localized: "Select")
        navigationController?.setToolbarHidden(!editing, animated: animated)
        if !editing {
            collectionView.indexPathsForSelectedItems?.forEach { collectionView.deselectItem(at: $0, animated: false) }
        }
        setNeedsUpdateProperties()
    }

    private func updateToolbar() {
        let count = collectionView?.indexPathsForSelectedItems?.count ?? 0
        downloadButton.isEnabled = count > 0 && model.isConnected
        downloadButton.title = count > 0 ? String(localized: "Download \(count)") : String(localized: "Download")
    }

    private func selectNotImported() {
        let snapshot = dataSource.snapshot()
        for section in snapshot.sectionIdentifiers {
            for handle in snapshot.itemIdentifiers(inSection: section) where !model.isImported(handle) {
                if let indexPath = dataSource.indexPath(for: handle) {
                    collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
                }
            }
        }
        updateToolbar()
    }

    /// Header "Select" in edit mode picks a whole day.
    private func selectSection(_ section: Int) {
        if !isEditing { setEditing(true, animated: true) }
        for item in 0..<collectionView.numberOfItems(inSection: section) {
            collectionView.selectItem(at: IndexPath(item: item, section: section), animated: false, scrollPosition: [])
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

    private func downloadAllNew() {
        let handles = model.newHandles
        guard !handles.isEmpty else { return }
        var message = String(localized: "\(handles.count) photos and videos not on this phone yet will be downloaded.")
        if model.pendingInfoCount > 0 {
            message += "\n" + String(localized: "\(model.pendingInfoCount) items are still being read and are not included.")
        }
        let alert = UIAlertController(title: String(localized: "Download New"), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Download"), style: .default) { [weak self] _ in
            Task { await self?.model.download(handles) }
        })
        present(alert, animated: true)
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
        guard let handle = dataSource.itemIdentifier(for: indexPath), let index = handles.firstIndex(of: handle) else { return }
        let viewer = PhotoViewerViewController(model: model, handles: handles, startIndex: index)
        navigationController?.pushViewController(viewer, animated: true)
    }

    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        updateToolbar()
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        let handles = indexPaths.compactMap { dataSource.itemIdentifier(for: $0) }
        guard !handles.isEmpty, model.isConnected else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Download"), image: UIImage(systemName: "arrow.down.circle")) { _ in
                    Task { await self?.model.download(handles) }
                },
            ])
        })
    }
}

/// Day header: date on the left, item count and a "Select" shortcut on the right.
final class GalleryHeaderView: UICollectionReusableView {
    private let titleLabel = UILabel()
    private let selectButton = UIButton(configuration: .plain())
    private var onSelect: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let background = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        background.frame = bounds
        background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(background)

        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        selectButton.configuration?.buttonSize = .small
        selectButton.translatesAutoresizingMaskIntoConstraints = false
        selectButton.addAction(UIAction { [weak self] _ in self?.onSelect?() }, for: .primaryActionTriggered)
        addSubview(titleLabel)
        addSubview(selectButton)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            titleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            selectButton.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            selectButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            selectButton.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(title: String, count: Int, onSelect: @escaping () -> Void) {
        titleLabel.text = title
        selectButton.configuration?.title = String(localized: "\(count) · Select")
        self.onSelect = onSelect
    }
}

/// Grid cell: thumbnail plus small badges (video, RAW, downloaded, queued).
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
        if imported { badges.addArrangedSubview(Self.badge("checkmark.circle.fill")) }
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
