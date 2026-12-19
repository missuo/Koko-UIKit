import FujiPTP
import KokoCore
import UIKit

/// Full-screen pager over the gallery's photos.
final class PhotoViewerViewController: UIPageViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private let model: GalleryModel
    private let handles: [UInt32]
    private var currentIndex: Int

    init(model: GalleryModel, handles: [UInt32], startIndex: Int) {
        self.model = model
        self.handles = handles
        self.currentIndex = startIndex
        super.init(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 12])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemBackground
        dataSource = self
        delegate = self
        setViewControllers([page(at: currentIndex)], direction: .forward, animated: false)
        updateTitle()
        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(image: UIImage(systemName: "arrow.down.circle"), primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                Task { await self.model.download([self.handles[self.currentIndex]]) }
            }),
            UIBarButtonItem(image: UIImage(systemName: "info.circle"), primaryAction: UIAction { [weak self] _ in
                self?.showInfo()
            }),
        ]
    }

    private func page(at index: Int) -> PhotoPageViewController {
        PhotoPageViewController(model: model, handle: handles[index], index: index)
    }

    private func updateTitle() {
        title = model.infos[handles[currentIndex]]?.filename ?? "\(currentIndex + 1) / \(handles.count)"
    }

    private func showInfo() {
        let handle = handles[currentIndex]
        guard let info = model.infos[handle] else { return }
        var lines = [info.filename, StatusText.bytes(info.size)]
        if info.imageWidth > 0 { lines.append("\(info.imageWidth) × \(info.imageHeight)") }
        if let date = info.captureDate, let value = Calendar.current.date(from: date) {
            lines.append(value.formatted(date: .abbreviated, time: .standard))
        }
        if model.isImported(handle) { lines.append(String(localized: "Already downloaded")) }
        let alert = UIAlertController(title: String(localized: "Info"), message: lines.joined(separator: "\n"), preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: String(localized: "Done"), style: .cancel))
        alert.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItems?.last
        present(alert, animated: true)
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let page = viewController as? PhotoPageViewController, page.index > 0 else { return nil }
        return self.page(at: page.index - 1)
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let page = viewController as? PhotoPageViewController, page.index < handles.count - 1 else { return nil }
        return self.page(at: page.index + 1)
    }

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let page = viewControllers?.first as? PhotoPageViewController else { return }
        currentIndex = page.index
        updateTitle()
    }
}

/// One zoomable photo: the thumbnail at once, then a camera-resized JPEG.
final class PhotoPageViewController: UIViewController, UIScrollViewDelegate {
    let index: Int
    private let model: GalleryModel
    private let handle: UInt32
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let noteLabel = UILabel()
    private var loadTask: Task<Void, Never>?

    init(model: GalleryModel, handle: UInt32, index: Int) {
        self.model = model
        self.handle = handle
        self.index = index
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.maximumZoomScale = 4
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.frame = scrollView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.addSubview(imageView)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.font = .preferredFont(forTextStyle: .footnote)
        noteLabel.textColor = .secondaryLabel
        noteLabel.textAlignment = .center
        noteLabel.numberOfLines = 0
        view.addSubview(spinner)
        view.addSubview(noteLabel)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
            noteLabel.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
            noteLabel.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
            noteLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        if let data = model.thumbnails[handle] { imageView.image = UIImage(data: data) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard loadTask == nil else { return }
        if let info = model.infos[handle], info.isVideo || info.isRAW {
            noteLabel.text = info.isVideo
                ? String(localized: "Videos play after downloading.")
                : String(localized: "RAW preview shows the embedded thumbnail. Download to keep the full file.")
            return
        }
        spinner.startAnimating()
        loadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.spinner.stopAnimating() }
            do {
                let url = try await model.preview(handle)
                let image = await Task.detached { UIImage(contentsOfFile: url.path(percentEncoded: false))?.preparingForDisplay() }.value
                if let image { imageView.image = image }
            } catch {
                noteLabel.text = String(localized: "Preview unavailable: \(String(describing: error))")
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        loadTask?.cancel()
        loadTask = nil
        scrollView.setZoomScale(1, animated: false)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1 {
            scrollView.setZoomScale(1, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let size = CGSize(width: scrollView.bounds.width / 2.5, height: scrollView.bounds.height / 2.5)
            scrollView.zoom(to: CGRect(origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), size: size), animated: true)
        }
    }
}
