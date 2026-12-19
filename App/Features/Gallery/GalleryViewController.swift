import FujiPTP
import ImageIO
import KokoCore
import UIKit

/// The camera's photos as a grid grouped by day. The last listing shows at
/// once from cache; thumbnails load as cells appear.
///
/// Scrolling stays smooth while the card is read: thumbnails are decoded off
/// the main thread and cached, only cells whose data changed are refreshed,
/// and regrouping (photos moving into their day) waits until scrolling stops.
final class GalleryViewController: UIViewController, UICollectionViewDelegate {
    private let model: GalleryModel
    private let environment: AppEnvironment
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<String, UInt32>!
    private let statusView = UIContentUnavailableView(configuration: .loading())
    private var lastFinishedJobs = -1

    /// Selected photos (edit mode). Kept here, not in the collection view, so
    /// it survives regrouping and collapsed days.
    private var selected: Set<UInt32> = []
    private var collapsed: Set<String> = []
    private var sections: [GallerySection] = []
    private var pendingSections: [GallerySection]?
    private let images = NSCache<NSNumber, UIImage>()
    private var decoding: Set<UInt32> = []
    /// Thumbnail decoding stays off Swift's cooperative pool: blocking image
    /// work there starves every other task (loading, event polling, reconnect).
    private let decodeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "gallery.decode"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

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
    /// Compact so the All / New switch keeps its room in the title.
    private lazy var downloadNewButton: UIBarButtonItem = {
        let item = UIBarButtonItem(image: UIImage(systemName: "arrow.down.circle"), primaryAction: UIAction { [weak self] _ in
            self?.downloadAllNew()
        })
        item.accessibilityLabel = String(localized: "Download New")
        return item
    }()
    private lazy var downloadButton = UIBarButtonItem(title: String(localized: "Download"), primaryAction: UIAction { [weak self] _ in
        self?.downloadSelection()
    })
    private lazy var selectNewButton = UIBarButtonItem(title: String(localized: "Select New"), primaryAction: UIAction { [weak self] _ in
        self?.toggleSelectNew()
    })

    private let spinner = UIActivityIndicatorView(style: .medium)
    private lazy var spinnerItem: UIBarButtonItem = {
        let item = UIBarButtonItem(customView: spinner)
        item.hidesSharedBackground = true
        return item
    }()

    init(model: GalleryModel, environment: AppEnvironment) {
        self.model = model
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
        images.countLimit = 800
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var collapsedKey: String { "GalleryCollapsed.\(model.camera?.id.uuidString ?? "none")" }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Photos")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemBackground
        collapsed = Set(UserDefaults.standard.stringArray(forKey: collapsedKey) ?? [])

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: Self.layout())
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.delegate = self
        view.addSubview(collectionView)

        statusView.frame = view.bounds
        statusView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(statusView)

        let cell = UICollectionView.CellRegistration<GalleryCell, UInt32> { [weak self] cell, _, handle in
            guard let self else { return }
            cell.configure(
                image: image(for: handle),
                info: model.infos[handle],
                imported: model.isImported(handle),
                queued: model.isQueued(handle),
                selected: isEditing ? selected.contains(handle) : nil
            )
        }
        let header = UICollectionView.SupplementaryRegistration<GalleryHeaderView>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] view, _, indexPath in
            guard let self, let id = dataSource.sectionIdentifier(for: indexPath.section) else { return }
            configureHeader(view, section: id)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, handle in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: handle)
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
        model.onItemsLoaded = { [weak self] sections in self?.receive(sections) }
        model.onItemsChanged = { [weak self] handles in self?.refresh(handles) }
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
        // No status text under the title: a small spinner while connecting,
        // a reconnect button when offline, and messages only in the middle of
        // an empty screen.
        var busy = false
        switch model.phase {
        case .idle, .connecting, .loading:
            busy = true
            let text = if case .loading = model.phase {
                String(localized: "Reading the memory card…")
            } else {
                StatusText.wifi(environment.coordinator.wifiPhase) ?? String(localized: "Connecting to the camera…")
            }
            showStatus(hasItems ? nil : loading(text))
        case .loaded:
            busy = model.pendingInfoCount > 0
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
        }
        navigationItem.subtitle = nil
        updateTitle()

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
            downloadNewButton.badge = .count(model.newCount)
            downloadNewButton.accessibilityValue = String(localized: "\(model.newCount) new")
            left.append(downloadNewButton)
        }
        if case .failed = model.phase, hasItems {
            let item = UIBarButtonItem(image: UIImage(systemName: "wifi.slash"), primaryAction: UIAction { [weak self] _ in self?.reconnect() })
            item.accessibilityLabel = String(localized: "Offline. Reconnect")
            left.append(item)
        } else if busy && hasItems && !isEditing {
            spinner.startAnimating()
            left.append(spinnerItem)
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

    // MARK: Data

    private var isScrolling: Bool {
        collectionView.isDragging || collectionView.isDecelerating || collectionView.isTracking
    }

    private func receive(_ sections: [GallerySection]) {
        // Regrouping moves photos under the finger; wait until scrolling stops.
        if isScrolling && !self.sections.isEmpty {
            pendingSections = sections
            return
        }
        apply(sections)
    }

    private func applyPendingSections() {
        guard let pending = pendingSections, !isScrolling else { return }
        pendingSections = nil
        apply(pending)
    }

    private func apply(_ sections: [GallerySection]) {
        self.sections = sections
        var snapshot = NSDiffableDataSourceSnapshot<String, UInt32>()
        for section in sections {
            snapshot.appendSections([section.id])
            if !collapsed.contains(section.id) {
                snapshot.appendItems(section.handles, toSection: section.id)
            }
        }
        dataSource.apply(snapshot, animatingDifferences: false)
        refreshHeaders()
        #if DEBUG
        // -KokoGallerySelectDemo: open in select mode with a few photos picked (screenshots).
        if !didSelectDemo, UserDefaults.standard.bool(forKey: "KokoGallerySelectDemo"), let first = sections.first, first.handles.count > 4 {
            didSelectDemo = true
            setEditing(true, animated: false)
            setSelected(first.handles.prefix(4), true)
        }
        #endif
    }

    #if DEBUG
    private var didSelectDemo = false
    #endif

    /// Re-applies the current sections (collapse / expand).
    private func reapply(animated: Bool) {
        var snapshot = NSDiffableDataSourceSnapshot<String, UInt32>()
        for section in sections {
            snapshot.appendSections([section.id])
            if !collapsed.contains(section.id) {
                snapshot.appendItems(section.handles, toSection: section.id)
            }
        }
        dataSource.apply(snapshot, animatingDifferences: animated)
        refreshHeaders()
    }

    /// Thumbnails / info arrived: refresh just those cells, if on screen.
    private func refresh(_ handles: Set<UInt32>) {
        for handle in handles { images.removeObject(forKey: NSNumber(value: handle)) }
        let visible = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }.filter(handles.contains)
        guard !visible.isEmpty else { return }
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems(visible)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func reconfigure(_ handles: [UInt32]) {
        var snapshot = dataSource.snapshot()
        let present = handles.filter { snapshot.indexOfItem($0) != nil }
        guard !present.isEmpty else { return }
        snapshot.reconfigureItems(present)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// Decoded, display-ready thumbnail; decodes off the main thread on a miss.
    private func image(for handle: UInt32) -> UIImage? {
        let key = NSNumber(value: handle)
        if let image = images.object(forKey: key) { return image }
        guard let data = model.thumbnails[handle], !decoding.contains(handle) else { return nil }
        decoding.insert(handle)
        let info = model.infos[handle]
        let orientation = info?.orientation ?? 1
        let aspect: CGFloat? = info.flatMap { info in
            let w = CGFloat(info.imageWidth), h = CGFloat(info.imageHeight)
            return w > 0 && h > 0 ? max(w, h) / min(w, h) : nil
        }
        let side = 240 * (view.window?.screen.scale ?? 3) / 3
        decodeQueue.addOperation { [weak self] in
            let image = GalleryCell.decode(data, orientation: orientation, maxSide: side, aspect: aspect)
            DispatchQueue.main.async {
                guard let self else { return }
                self.decoding.remove(handle)
                if let image {
                    self.images.setObject(image, forKey: key)
                    self.reconfigure([handle])
                }
            }
        }
        return nil
    }

    // MARK: Headers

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

    private func configureHeader(_ view: GalleryHeaderView, section id: String) {
        guard let section = sections.first(where: { $0.id == id }) else { return }
        let picked = section.handles.lazy.filter(selected.contains).count
        let state: GalleryHeaderView.Selection = picked == 0 ? .none : (picked == section.handles.count ? .all : .some)
        view.configure(
            title: Self.title(for: section),
            count: section.handles.count,
            collapsed: collapsed.contains(id),
            selection: isEditing ? state : nil,
            onToggleCollapse: { [weak self] in self?.toggleCollapse(id) },
            onSelect: { [weak self] in self?.toggleSelection(ofSection: id) }
        )
    }

    private func refreshHeaders() {
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
            guard let view = collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: indexPath) as? GalleryHeaderView,
                  let id = dataSource.sectionIdentifier(for: indexPath.section) else { continue }
            configureHeader(view, section: id)
        }
    }

    private func toggleCollapse(_ id: String) {
        if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) }
        UserDefaults.standard.set(Array(collapsed), forKey: collapsedKey)
        if let pending = pendingSections { pendingSections = nil; sections = pending }
        reapply(animated: true)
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
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(58)),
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
        if !editing { selected.removeAll() }
        selectButton.title = editing ? String(localized: "Done") : String(localized: "Select")
        navigationController?.setToolbarHidden(!editing, animated: animated)
        reconfigure(collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) })
        refreshHeaders()
        setNeedsUpdateProperties()
    }

    /// Edit mode shows how many photos are picked in place of All / New.
    private func updateTitle() {
        if isEditing {
            navigationItem.titleView = nil
            navigationItem.title = selected.isEmpty
                ? String(localized: "Select Photos")
                : String(localized: "\(selected.count) Selected")
        } else {
            navigationItem.titleView = filterControl
            navigationItem.title = String(localized: "Photos")
        }
    }

    private func updateToolbar() {
        let count = selected.count
        downloadButton.isEnabled = count > 0 && model.isConnected
        downloadButton.title = count > 0 ? String(localized: "Download \(count)") : String(localized: "Download")
        selectNewButton.title = count > 0 ? String(localized: "Deselect All") : String(localized: "Select New")
        updateTitle()
    }

    private func setSelected(_ handles: some Sequence<UInt32>, _ on: Bool) {
        var touched: [UInt32] = []
        for handle in handles where selected.contains(handle) != on {
            if on { selected.insert(handle) } else { selected.remove(handle) }
            touched.append(handle)
        }
        reconfigure(touched)
        refreshHeaders()
        updateToolbar()
    }

    private func toggleSelectNew() {
        if !selected.isEmpty {
            setSelected(Array(selected), false)
        } else {
            setSelected(sections.flatMap(\.handles).filter { !model.isImported($0) }, true)
        }
    }

    /// Header "Select" picks a whole day (also when collapsed); again to clear.
    private func toggleSelection(ofSection id: String) {
        guard let section = sections.first(where: { $0.id == id }) else { return }
        if !isEditing { setEditing(true, animated: true) }
        let allSelected = section.handles.allSatisfy(selected.contains)
        setSelected(section.handles, !allSelected)
    }

    private func downloadSelection() {
        let order = sections.flatMap(\.handles)
        let handles = order.filter(selected.contains)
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
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let handle = dataSource.itemIdentifier(for: indexPath) else { return }
        if isEditing {
            // Tap toggles: a selected photo is deselected again.
            setSelected([handle], !selected.contains(handle))
            return
        }
        let handles = dataSource.snapshot().itemIdentifiers
        guard let index = handles.firstIndex(of: handle) else { return }
        let viewer = PhotoViewerViewController(model: model, handles: handles, startIndex: index)
        navigationController?.pushViewController(viewer, animated: true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { applyPendingSections() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        applyPendingSections()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        applyPendingSections()
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        let handles = indexPaths.compactMap { dataSource.itemIdentifier(for: $0) }
        guard !handles.isEmpty, model.isConnected, !isEditing else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Download"), image: UIImage(systemName: "arrow.down.circle")) { _ in
                    Task { await self?.model.download(handles) }
                },
            ])
        })
    }
}

/// Day header: the date in bold with the photo count under it; a chevron on
/// the right folds the day. In select mode the right side is a round check:
/// empty, partly filled or filled, tap to pick or clear the whole day.
final class GalleryHeaderView: UICollectionReusableView {
    enum Selection { case none, some, all }

    private let titleLabel = UILabel()
    private let countLabel = UILabel()
    private let chevron = UIImageView()
    private let checkButton = UIButton(type: .system)
    private var onToggleCollapse: (() -> Void)?
    private var onSelect: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let background = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        background.frame = bounds
        background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(background)

        titleLabel.font = UIFont.preferredFont(forTextStyle: .title3).withWeight(.bold)
        titleLabel.adjustsFontForContentSizeCategory = true
        countLabel.font = .preferredFont(forTextStyle: .footnote)
        countLabel.textColor = .secondaryLabel
        countLabel.adjustsFontForContentSizeCategory = true
        let labels = UIStackView(arrangedSubviews: [titleLabel, countLabel])
        labels.axis = .vertical
        labels.spacing = 1

        chevron.image = UIImage(systemName: "chevron.down")
        chevron.preferredSymbolConfiguration = .init(pointSize: 14, weight: .semibold)
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .center
        checkButton.addAction(UIAction { [weak self] _ in self?.onSelect?() }, for: .primaryActionTriggered)

        let row = UIStackView(arrangedSubviews: [labels, UIView(), chevron, checkButton])
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            chevron.widthAnchor.constraint(equalToConstant: 24),
            checkButton.widthAnchor.constraint(equalToConstant: 32),
            checkButton.heightAnchor.constraint(equalToConstant: 32),
            row.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        labels.isAccessibilityElement = true
        labels.accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        if !checkButton.isHidden, checkButton.bounds.insetBy(dx: -8, dy: -8).contains(gesture.location(in: checkButton)) { return }
        onToggleCollapse?()
    }

    func configure(title: String, count: Int, collapsed: Bool, selection: Selection?,
                   onToggleCollapse: @escaping () -> Void, onSelect: @escaping () -> Void) {
        titleLabel.text = title
        countLabel.text = String(localized: "\(count) items")
        chevron.transform = collapsed ? CGAffineTransform(rotationAngle: -.pi / 2) : .identity
        if let selection {
            checkButton.isHidden = false
            chevron.isHidden = true
            let (symbol, color): (String, UIColor) = switch selection {
            case .none: ("circle", .tertiaryLabel)
            case .some: ("minus.circle.fill", .tintColor)
            case .all: ("checkmark.circle.fill", .tintColor)
            }
            checkButton.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)), for: .normal)
            checkButton.tintColor = color
            checkButton.accessibilityLabel = selection == .all ? String(localized: "Deselect this day") : String(localized: "Select this day")
        } else {
            checkButton.isHidden = true
            chevron.isHidden = false
        }
        self.onToggleCollapse = onToggleCollapse
        self.onSelect = onSelect
        let state = collapsed ? String(localized: "collapsed") : String(localized: "expanded")
        (titleLabel.superview as? UIStackView)?.accessibilityLabel = "\(title), \(countLabel.text ?? ""), \(state)"
    }
}

/// Grid cell: thumbnail, a soft scrim with RAW / video / on-iPhone badges, and
/// in select mode a round check (hollow, filled when picked).
final class GalleryCell: UICollectionViewCell {
    private let imageView = UIImageView()
    private let scrim = CAGradientLayer()
    private let badges = UIStackView()
    private let status = UIImageView()
    private let check = UIImageView()
    private let dim = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemBackground
        contentView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.frame = contentView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(imageView)

        scrim.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.45).cgColor]
        scrim.locations = [0.55, 1]
        contentView.layer.addSublayer(scrim)

        dim.backgroundColor = UIColor.white.withAlphaComponent(0.25)
        dim.frame = contentView.bounds
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.isHidden = true
        contentView.addSubview(dim)

        badges.axis = .horizontal
        badges.spacing = 4
        badges.alignment = .center
        badges.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(badges)

        status.tintColor = .white
        status.preferredSymbolConfiguration = .init(pointSize: 11, weight: .semibold)
        status.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(status)

        check.translatesAutoresizingMaskIntoConstraints = false
        check.preferredSymbolConfiguration = .init(pointSize: 21, weight: .regular)
        check.layer.shadowColor = UIColor.black.cgColor
        check.layer.shadowOpacity = 0.35
        check.layer.shadowRadius = 2
        check.layer.shadowOffset = .zero
        contentView.addSubview(check)

        NSLayoutConstraint.activate([
            badges.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),
            badges.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            status.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            status.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 5),
            check.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            check.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrim.frame = contentView.bounds
        CATransaction.commit()
    }

    /// `selected` is nil outside select mode.
    func configure(image: UIImage?, info: PTPObjectInfo?, imported: Bool, queued: Bool, selected: Bool?) {
        if let image {
            imageView.image = image
            imageView.contentMode = .scaleAspectFill
        } else {
            // Not decoded yet, or the camera has no thumbnail for this file.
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
        scrim.isHidden = badges.arrangedSubviews.isEmpty && selected == nil

        // On this phone already (or on its way): top right, out of the check's way.
        if imported {
            status.image = UIImage(systemName: "iphone")
            status.isHidden = false
            accessibilityValue = String(localized: "On iPhone")
        } else if queued {
            status.image = UIImage(systemName: "arrow.down.circle")
            status.isHidden = false
            accessibilityValue = String(localized: "Downloading")
        } else {
            status.isHidden = true
            accessibilityValue = nil
        }
        status.layer.shadowColor = UIColor.black.cgColor
        status.layer.shadowOpacity = 0.6
        status.layer.shadowRadius = 2
        status.layer.shadowOffset = .zero

        switch selected {
        case nil:
            check.isHidden = true
            dim.isHidden = true
            accessibilityTraits = .button
        case false?:
            check.isHidden = false
            check.image = UIImage(systemName: "circle")
            check.tintColor = .white
            check.backgroundColor = .clear
            dim.isHidden = true
            accessibilityTraits = .button
        case true?:
            check.isHidden = false
            check.image = UIImage(systemName: "checkmark.circle.fill")
            check.tintColor = .tintColor
            check.backgroundColor = .white
            check.layer.cornerRadius = 10
            dim.isHidden = false
            accessibilityTraits = [.button, .selected]
        }
    }

    /// ImageIO decodes straight to the target size (subsampling large JPEGs),
    /// so even a full-size image used as a thumbnail stays cheap. Fuji
    /// thumbnails are 4:3 with black bands for 3:2 photos: `aspect` (the
    /// photo's long/short side ratio) crops them away.
    nonisolated static func decode(_ data: Data, orientation: Int, maxSide: CGFloat, aspect: CGFloat?) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceCreateThumbnailWithTransform: false,   // orientation comes from the camera's object info
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard var cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        if let target = aspect ?? (hasBlackBands(cgImage) ? 1.5 : nil), let cropped = cropBands(cgImage, toAspect: target) {
            cgImage = cropped
        }
        return oriented(UIImage(cgImage: cgImage), orientation)
    }

    /// A 4:3 thumbnail whose top and bottom rows are black: a 3:2 photo
    /// letterboxed by the camera (used when the photo's size is unknown).
    nonisolated private static func hasBlackBands(_ image: CGImage) -> Bool {
        let w = image.width, h = image.height
        guard w > h, abs(CGFloat(w) / CGFloat(h) - 4.0 / 3.0) < 0.05 else { return false }
        let side = 24, rows = 18
        var pixels = [UInt8](repeating: 0, count: side * rows * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: rows, bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: rows))
            return true
        }
        guard drawn else { return false }
        func rowIsBlack(_ row: Int) -> Bool {
            (0..<side).allSatisfy { x in
                let i = (row * side + x) * 4
                return Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2]) < 36
            }
        }
        return rowIsBlack(0) && rowIsBlack(rows - 1)
    }

    nonisolated private static func cropBands(_ image: CGImage, toAspect aspect: CGFloat) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let landscape = w >= h
        let current = landscape ? w / h : h / w
        guard abs(current - aspect) / aspect > 0.03 else { return nil }
        var rect = CGRect(x: 0, y: 0, width: w, height: h)
        if landscape {
            if current < aspect { rect.size.height = (w / aspect).rounded(); rect.origin.y = ((h - rect.height) / 2).rounded() }
            else { rect.size.width = (h * aspect).rounded(); rect.origin.x = ((w - rect.width) / 2).rounded() }
        } else {
            if current < aspect { rect.size.width = (h / aspect).rounded(); rect.origin.x = ((w - rect.width) / 2).rounded() }
            else { rect.size.height = (w * aspect).rounded(); rect.origin.y = ((h - rect.height) / 2).rounded() }
        }
        return image.cropping(to: rect)
    }

    nonisolated private static func oriented(_ image: UIImage, _ orientation: Int) -> UIImage {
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
        view.preferredSymbolConfiguration = .init(pointSize: 11, weight: .semibold)
        return view
    }

    private static func label(_ text: String) -> UIView {
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 10, weight: .bold)
        label.textColor = .white
        return label
    }
}
