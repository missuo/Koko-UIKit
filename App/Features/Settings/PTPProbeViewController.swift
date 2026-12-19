import FujiPTP
import KokoCore
import UIKit

/// Developer screen: run `PTPProbe` against an IP address.
///
/// Rendering happens in `updateProperties()`: UIKit (iOS 26) tracks the
/// `@Observable` reads there and calls it again whenever the probe changes.
final class PTPProbeViewController: UIViewController {
    private static let hostDefaultsKey = "PTPProbeLastHost"

    private let probe: PTPProbe

    private let hostField = UITextField()
    private let transportControl = UISegmentedControl(items: [
        String(localized: "Bluetooth handoff"),
        String(localized: "Wireless comm."),
    ])
    private let connectButton = UIButton(configuration: .prominentGlass())
    private let statusLabel = UILabel()
    private let progressLabel = UILabel()

    init(probe: PTPProbe) {
        self.probe = probe
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "PTP/IP Test")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground

        hostField.text = UserDefaults.standard.string(forKey: Self.hostDefaultsKey) ?? "192.168.0.1"
        hostField.placeholder = "192.168.0.1"
        hostField.borderStyle = .roundedRect
        hostField.keyboardType = .numbersAndPunctuation
        hostField.autocorrectionType = .no
        hostField.autocapitalizationType = .none
        hostField.clearButtonMode = .whileEditing
        hostField.font = .monospacedSystemFont(ofSize: UIFont.labelFontSize, weight: .regular)

        transportControl.selectedSegmentIndex = 0

        connectButton.configuration?.title = String(localized: "Connect")
        connectButton.addAction(UIAction { [weak self] _ in self?.connect() }, for: .primaryActionTriggered)

        statusLabel.numberOfLines = 0
        statusLabel.font = .preferredFont(forTextStyle: .headline)
        statusLabel.adjustsFontForContentSizeCategory = true

        progressLabel.numberOfLines = 0
        progressLabel.font = .preferredFont(forTextStyle: .footnote)
        progressLabel.adjustsFontForContentSizeCategory = true
        progressLabel.textColor = .secondaryLabel

        let stack = UIStackView(arrangedSubviews: [hostField, transportControl, connectButton, statusLabel, progressLabel])
        stack.axis = .vertical
        stack.spacing = 16
        stack.setCustomSpacing(24, after: connectButton)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        let guide = view.readableContentGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
        ])
    }

    override func updateProperties() {
        super.updateProperties()

        connectButton.isEnabled = !probe.isRunning
        connectButton.configuration?.showsActivityIndicator = probe.isRunning

        switch probe.state {
        case .idle:
            statusLabel.text = String(localized: "Not connected")
            statusLabel.textColor = .secondaryLabel
        case .running(let host):
            statusLabel.text = String(localized: "Connecting to \(host)…")
            statusLabel.textColor = .label
        case .succeeded(let name, let count, let elapsed):
            let seconds = elapsed.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow))
            statusLabel.text = String(localized: "\(name): \(count) objects (\(seconds))")
            statusLabel.textColor = .systemGreen
        case .failed(let message):
            statusLabel.text = message
            statusLabel.textColor = .systemRed
        }

        progressLabel.text = probe.progress.joined(separator: "\n")
    }

    private func connect() {
        view.endEditing(true)
        let host = (hostField.text ?? "").trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        UserDefaults.standard.set(host, forKey: Self.hostDefaultsKey)
        let transport: PTPTransport = transportControl.selectedSegmentIndex == 0 ? .bluetoothHandoff : .wirelessCommunication
        Task { await probe.run(host: host, transport: transport) }
    }
}
