import KokoCore
import UIKit

/// Waits for images the user picks on the camera with "Transfer to smartphone".
final class ReceiveViewController: UIViewController {
    private let environment: AppEnvironment
    private let statusView = UIContentUnavailableView(configuration: .empty())
    private var started = false

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Receive")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground
        statusView.frame = view.bounds
        statusView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(statusView)
        begin()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent { environment.receive.end() }
    }

    private func begin() {
        started = true
        Task {
            do {
                try await environment.receive.begin()
            } catch {
                started = false
                setNeedsUpdateProperties()
            }
        }
    }

    override func updateProperties() {
        super.updateProperties()
        let coordinator = environment.coordinator
        let receive = environment.receive
        var config: UIContentUnavailableConfiguration
        switch coordinator.wifiPhase {
        case .ready(let state):
            config = .empty()
            config.image = UIImage(systemName: "square.and.arrow.down.on.square")
            if state == .multipleTransfer {
                config.text = String(localized: "Receiving from the camera")
                config.secondaryText = receive.receivedCount > 0
                    ? String(localized: "\(receive.receivedCount) images queued. They are saved as they arrive.")
                    : String(localized: "Waiting for the first image…")
            } else {
                config.text = String(localized: "Connected")
                config.secondaryText = String(localized: "On the camera, press ▶︎, open MENU › Transfer to Smartphone (or Image Transfer Order) and choose the images.")
            }
            var transfers = UIButton.Configuration.glass()
            transfers.title = String(localized: "Show Transfers")
            config.button = transfers
            config.buttonProperties.primaryAction = UIAction { [weak self] _ in
                guard let self else { return }
                navigationController?.pushViewController(TransfersViewController(environment: environment), animated: true)
            }
        case .failed(let message):
            config = .empty()
            config.image = UIImage(systemName: "wifi.exclamationmark")
            config.text = String(localized: "Can't reach the camera")
            config.secondaryText = message
            var retry = UIButton.Configuration.prominentGlass()
            retry.title = String(localized: "Try Again")
            config.button = retry
            config.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.begin() }
        default:
            config = .loading()
            config.text = StatusText.wifi(coordinator.wifiPhase) ?? String(localized: "Connecting…")
        }
        _ = receive.receivedCount
        statusView.configuration = config
    }
}
