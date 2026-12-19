import FujiPTP
import KokoCore
import MapKit
import UIKit

/// Full details of one photo: file, exposure, Fuji film simulation and the
/// location on a map. EXIF comes from the head of the original file.
final class PhotoInfoViewController: UICollectionViewController {
    private struct Row: Hashable {
        var section: Int
        var title: String
        var value: String
    }

    private let model: GalleryModel
    private let handle: UInt32
    private var metadata: PhotoMetadata?
    private var errorText: String?
    private var dataSource: UICollectionViewDiffableDataSource<Int, Row>!
    private let mapView = MKMapView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    init(model: GalleryModel, handle: UInt32) {
        self.model = model
        self.handle = handle
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.headerMode = .supplementary
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static let sectionTitles = [
        String(localized: "File"), String(localized: "Camera"), String(localized: "Exposure"),
        String(localized: "Look"), String(localized: "Location"),
    ]

    override func viewDidLoad() {
        super.viewDidLoad()
        title = model.infos[handle]?.filename ?? String(localized: "Info")
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        navigationItem.leftBarButtonItem = UIBarButtonItem(customView: spinner)

        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Row> { cell, _, row in
            var content = UIListContentConfiguration.valueCell()
            content.text = row.title
            content.secondaryText = row.value
            content.secondaryTextProperties.numberOfLines = 0
            cell.contentConfiguration = content
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] view, _, indexPath in
            var content = UIListContentConfiguration.header()
            let section = self?.dataSource.sectionIdentifier(for: indexPath.section) ?? 0
            content.text = Self.sectionTitles[section]
            view.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, row in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: row)
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }

        mapView.isUserInteractionEnabled = false
        mapView.layer.cornerRadius = 16
        mapView.clipsToBounds = true
        mapView.isHidden = true

        applyRows()
        load()
    }

    private func load() {
        spinner.startAnimating()
        Task {
            defer { spinner.stopAnimating() }
            do {
                metadata = try await model.metadata(handle)
                if metadata?.isEmpty == true { errorText = String(localized: "The camera returned no shooting data for this file.") }
            } catch {
                errorText = model.isConnected
                    ? String(localized: "Couldn't read shooting data: \(String(describing: error))")
                    : String(localized: "Connect to the camera to read shooting data.")
            }
            applyRows()
        }
    }

    private func applyRows() {
        var sections: [Int: [Row]] = [:]
        func add(_ section: Int, _ title: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            sections[section, default: []].append(Row(section: section, title: title, value: value))
        }
        let info = model.infos[handle]
        let meta = metadata

        add(0, String(localized: "Name"), info?.filename)
        add(0, String(localized: "Size"), info.map { StatusText.bytes($0.size) })
        if let width = meta?.pixelWidth ?? info.map(\.imageWidth), let height = meta?.pixelHeight ?? info.map(\.imageHeight), width > 0 {
            add(0, String(localized: "Dimensions"), "\(width) × \(height) (\(String(format: "%.1f", Double(width * height) / 1_000_000)) MP)")
        }
        let taken = meta?.dateTaken ?? info?.captureDate.flatMap { Calendar.current.date(from: $0) }
        add(0, String(localized: "Taken"), taken?.formatted(date: .complete, time: .standard))
        add(0, String(localized: "On this phone"), model.isImported(handle) ? String(localized: "Downloaded") : String(localized: "Not downloaded"))

        add(1, String(localized: "Camera"), [meta?.make, meta?.model].compactMap { $0 }.joined(separator: " "))
        add(1, String(localized: "Lens"), meta?.lens)

        add(2, String(localized: "Shutter"), meta?.shutterText)
        add(2, String(localized: "Aperture"), meta?.apertureText)
        add(2, String(localized: "ISO"), meta?.iso.map(String.init))
        add(2, String(localized: "Exposure compensation"), meta?.exposureBiasText)
        add(2, String(localized: "Focal length"), meta?.focalLengthText)
        add(2, String(localized: "Mode"), meta?.exposureProgramText)
        add(2, String(localized: "Metering"), meta?.meteringText)
        add(2, String(localized: "Flash"), meta?.flashFired.map { $0 ? String(localized: "Fired") : String(localized: "Off") })

        add(3, String(localized: "Film simulation"), meta?.filmSimulation)
        add(3, String(localized: "White balance"), meta?.whiteBalance)
        add(3, String(localized: "Dynamic range"), meta?.dynamicRange)

        if let coordinate = meta?.coordinate {
            add(4, String(localized: "Coordinates"), String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude))
            add(4, String(localized: "Altitude"), meta?.altitude.map { String(format: "%.0f m", $0) })
            showMap(at: coordinate)
        } else if meta != nil {
            add(4, String(localized: "Coordinates"), String(localized: "No location in this photo"))
        }
        if let errorText { add(2, String(localized: "Note"), errorText) }

        var snapshot = NSDiffableDataSourceSnapshot<Int, Row>()
        for section in sections.keys.sorted() {
            snapshot.appendSections([section])
            snapshot.appendItems(sections[section]!, toSection: section)
        }
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func showMap(at coordinate: CLLocationCoordinate2D) {
        mapView.isHidden = false
        mapView.removeAnnotations(mapView.annotations)
        let pin = MKPointAnnotation()
        pin.coordinate = coordinate
        mapView.addAnnotation(pin)
        mapView.setRegion(MKCoordinateRegion(center: coordinate, latitudinalMeters: 800, longitudinalMeters: 800), animated: false)
        let width = collectionView.bounds.width
        mapView.frame = CGRect(x: 20, y: 8, width: max(width - 40, 100), height: 180)
        let footer = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 210))
        footer.addSubview(mapView)
        mapView.autoresizingMask = [.flexibleWidth]
        // Tapping the map opens Apple Maps at the spot.
        let tap = UIButton(frame: footer.bounds)
        tap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tap.addAction(UIAction { _ in
            let item = MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
            item.openInMaps()
        }, for: .primaryActionTriggered)
        footer.addSubview(tap)
        collectionView.backgroundView = nil
        collectionView.contentInset.bottom = 220
        footer.frame.origin.y = collectionView.contentSize.height
        mapFooter?.removeFromSuperview()
        mapFooter = footer
        collectionView.addSubview(footer)
    }

    private var mapFooter: UIView?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let mapFooter {
            mapFooter.frame = CGRect(x: 0, y: collectionView.contentSize.height, width: collectionView.bounds.width, height: 210)
        }
    }

    override func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool { false }
}
