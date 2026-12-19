import KokoCore
import UIKit

/// Live view with capture and exposure controls.
final class RemoteViewController: UIViewController {
    private let model: RemoteModel
    private let liveView = UIImageView()
    private let statusView = UIContentUnavailableView(configuration: .loading())
    private let captureButton = UIButton(type: .custom)
    private let controls = UIStackView()
    private let fpsLabel = UILabel()
    private var propertyButtons: [CameraProperty: UIButton] = [:]
    private var shownFrame: Data?
    private var decoding = false

    init(model: RemoteModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Remote")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark

        liveView.contentMode = .scaleAspectFit
        liveView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(liveView)

        statusView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusView)

        fpsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        fpsLabel.textColor = .secondaryLabel
        fpsLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(fpsLabel)

        var capture = UIButton.Configuration.prominentGlass()
        capture.image = UIImage(systemName: "circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 36))
        capture.cornerStyle = .capsule
        captureButton.configuration = capture
        captureButton.accessibilityLabel = String(localized: "Take photo")
        captureButton.addAction(UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            Task { await self?.model.capture() }
        }, for: .primaryActionTriggered)
        captureButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(captureButton)

        controls.axis = .horizontal
        controls.spacing = 8
        controls.distribution = .fillEqually
        controls.translatesAutoresizingMaskIntoConstraints = false
        let scroller = UIScrollView()
        scroller.showsHorizontalScrollIndicator = false
        scroller.translatesAutoresizingMaskIntoConstraints = false
        scroller.addSubview(controls)
        view.addSubview(scroller)

        for property in [CameraProperty.filmSimulation, .iso, .shutterSpeed, .aperture, .exposureCompensation, .whiteBalance, .focusMode] {
            var config = UIButton.Configuration.glass()
            config.titleAlignment = .center
            config.subtitle = property.title
            config.title = "–"
            config.buttonSize = .small
            let button = UIButton(configuration: config)
            button.showsMenuAsPrimaryAction = true
            button.isHidden = true
            propertyButtons[property] = button
            controls.addArrangedSubview(button)
        }

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            liveView.topAnchor.constraint(equalTo: safe.topAnchor),
            liveView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            liveView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            liveView.heightAnchor.constraint(equalTo: liveView.widthAnchor, multiplier: 2.0 / 3.0),
            statusView.topAnchor.constraint(equalTo: liveView.topAnchor),
            statusView.leadingAnchor.constraint(equalTo: liveView.leadingAnchor),
            statusView.trailingAnchor.constraint(equalTo: liveView.trailingAnchor),
            statusView.bottomAnchor.constraint(equalTo: liveView.bottomAnchor),
            fpsLabel.topAnchor.constraint(equalTo: liveView.bottomAnchor, constant: 4),
            fpsLabel.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            scroller.topAnchor.constraint(equalTo: fpsLabel.bottomAnchor, constant: 12),
            scroller.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroller.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroller.heightAnchor.constraint(equalToConstant: 56),
            controls.topAnchor.constraint(equalTo: scroller.contentLayoutGuide.topAnchor),
            controls.bottomAnchor.constraint(equalTo: scroller.contentLayoutGuide.bottomAnchor),
            controls.leadingAnchor.constraint(equalTo: scroller.contentLayoutGuide.leadingAnchor, constant: 16),
            controls.trailingAnchor.constraint(equalTo: scroller.contentLayoutGuide.trailingAnchor, constant: -16),
            controls.heightAnchor.constraint(equalTo: scroller.frameLayoutGuide.heightAnchor),
            captureButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            captureButton.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -24),
            captureButton.widthAnchor.constraint(equalToConstant: 84),
            captureButton.heightAnchor.constraint(equalToConstant: 84),
        ])

        Task { await model.start() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent { Task { await model.stop() } }
    }

    override func updateProperties() {
        super.updateProperties()
        switch model.phase {
        case .idle, .connecting:
            var config = UIContentUnavailableConfiguration.loading()
            config.text = String(localized: "Connecting to the camera…")
            statusView.configuration = config
            statusView.isHidden = false
        case .live:
            statusView.isHidden = model.frame != nil
            if model.frame == nil {
                var config = UIContentUnavailableConfiguration.loading()
                config.text = String(localized: "Starting live view…")
                statusView.configuration = config
            }
        case .unsupported:
            var config = UIContentUnavailableConfiguration.empty()
            config.image = UIImage(systemName: "camera.badge.ellipsis")
            config.text = String(localized: "Remote shooting isn't available")
            config.secondaryText = String(localized: "This camera or mode doesn't support remote control over Wi-Fi.")
            statusView.configuration = config
            statusView.isHidden = false
        case .failed(let message):
            var config = UIContentUnavailableConfiguration.empty()
            config.image = UIImage(systemName: "wifi.exclamationmark")
            config.text = String(localized: "Live view stopped")
            config.secondaryText = message
            statusView.configuration = config
            statusView.isHidden = false
        }
        captureButton.isEnabled = model.phase == .live && !model.isCapturing
        fpsLabel.text = model.phase == .live ? String(format: "%.0f fps", model.framesPerSecond) : nil

        if let frame = model.frame, frame != shownFrame { show(frame) }

        for (property, button) in propertyButtons {
            guard let state = model.properties[property] else {
                button.isHidden = true
                continue
            }
            button.isHidden = false
            button.configuration?.title = state.display
            button.isEnabled = state.writable && !state.choices.isEmpty
            button.menu = UIMenu(title: property.title, children: state.choices.map { value in
                UIAction(title: property.format(value), state: value == state.value ? .on : .off) { [weak self] _ in
                    Task { await self?.model.set(property, to: value) }
                }
            })
        }

        if let message = model.message, presentedViewController == nil {
            model.dismissMessage()
            presentError(message)
        }
    }

    /// Decode off the main thread; drop frames while one is decoding.
    private func show(_ frame: Data) {
        shownFrame = frame
        guard !decoding else { return }
        decoding = true
        Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) { UIImage(data: frame)?.preparingForDisplay() }.value
            guard let self else { return }
            decoding = false
            if let image { liveView.image = image }
            if let latest = model.frame, latest != frame { show(latest) }
        }
    }
}
