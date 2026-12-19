import FujiBLE
import KokoCore
import UIKit

/// Bluetooth remote release: half-press to focus, full press to shoot,
/// hold for bulb / continuous.
final class ShutterViewController: UIViewController {
    private let coordinator: CameraCoordinator
    private let statusLabel = UILabel()
    private let shutterButton = UIButton(type: .custom)
    private let focusButton = UIButton(configuration: .glass())
    private let holdSwitch = UISwitch()
    private var isPressed = false

    init(coordinator: CameraCoordinator) {
        self.coordinator = coordinator
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Shutter")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemBackground

        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        var shutter = UIButton.Configuration.prominentGlass()
        shutter.image = UIImage(systemName: "camera.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 44))
        shutter.cornerStyle = .capsule
        shutterButton.configuration = shutter
        shutterButton.accessibilityLabel = String(localized: "Shutter")
        shutterButton.addAction(UIAction { [weak self] _ in self?.pressDown() }, for: .touchDown)
        shutterButton.addAction(UIAction { [weak self] _ in self?.pressUp() }, for: [.touchUpInside, .touchUpOutside, .touchCancel])

        focusButton.configuration?.title = String(localized: "Half-press (focus)")
        focusButton.configuration?.image = UIImage(systemName: "scope")
        focusButton.configuration?.imagePadding = 8
        focusButton.addAction(UIAction { [weak self] _ in self?.send(.focus) }, for: .touchDown)
        focusButton.addAction(UIAction { [weak self] _ in self?.send(.release) }, for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let holdLabel = UILabel()
        holdLabel.text = String(localized: "Lock shutter (bulb)")
        holdLabel.font = .preferredFont(forTextStyle: .body)
        let holdRow = UIStackView(arrangedSubviews: [holdLabel, holdSwitch])
        holdRow.spacing = 12

        let stack = UIStackView(arrangedSubviews: [statusLabel, shutterButton, focusButton, holdRow])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 32
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
            shutterButton.widthAnchor.constraint(equalToConstant: 140),
            shutterButton.heightAnchor.constraint(equalToConstant: 140),
        ])
    }

    override func updateProperties() {
        super.updateProperties()
        let ready = coordinator.blePhase == .ready
        shutterButton.isEnabled = ready
        focusButton.isEnabled = ready
        let (text, color) = StatusText.ble(coordinator.blePhase)
        statusLabel.text = ready ? String(localized: "Connected over Bluetooth") : text
        statusLabel.textColor = ready ? .secondaryLabel : color
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isPressed { send(.release) }
    }

    private func pressDown() {
        if holdSwitch.isOn && isPressed {
            // Second tap ends a locked exposure.
            isPressed = false
            send(.release)
            return
        }
        isPressed = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        send(.press)
    }

    private func pressUp() {
        guard !holdSwitch.isOn, isPressed else { return }
        isPressed = false
        send(.release)
    }

    private func send(_ action: ShutterAction) {
        Task {
            do {
                try await coordinator.shutter(action)
            } catch {
                presentError(String(describing: error))
            }
        }
    }
}
