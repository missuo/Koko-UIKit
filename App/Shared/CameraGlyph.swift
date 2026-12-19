import UIKit

/// Koko's own front-view camera icons, drawn in code. One drawing per body
/// style (not per model); the model name only picks the style. Returned as
/// template images so they take the cell's status tint.
@MainActor
enum CameraGlyph {
    enum Style: Equatable {
        /// Flat top with an optical finder window (X100, X-Pro, X-E, GFX50R…).
        case rangefinder(fixedLens: Bool)
        /// Centre viewfinder hump (X-T, X-S, X-H).
        case slr
        /// Big centre hump and deep grip (GFX 50S / 100 / 100S / 100 II).
        case mediumFormat
        /// Flat top, no finder (X-A, X-M).
        case flat
        /// Small fixed-lens pocket camera (XF10, XQ, XF1, X10/20/30).
        case compact
        /// Fixed superzoom with a hump (X-S1).
        case bridge
    }

    static func style(for model: String?) -> Style {
        let m = (model ?? "").uppercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "_", with: "-")
        func has(_ prefix: String) -> Bool { m.hasPrefix(prefix) }
        if has("GFX") {
            return m.contains("50R") || m.contains("RF") ? .rangefinder(fixedLens: m.contains("RF")) : .mediumFormat
        }
        if has("X100") || has("XHALF") || has("X-HALF") { return .rangefinder(fixedLens: true) }
        if has("X-PRO") || has("X-E") { return .rangefinder(fixedLens: false) }
        if has("X-S1") && !has("X-S10") { return .bridge }
        if has("X-T") || has("X-S") || has("X-H") { return .slr }
        if has("X-A") || has("X-M") { return .flat }
        if has("XF") || has("XQ") || has("X10") || has("X20") || has("X30") || has("X70") { return .compact }
        return .slr
    }

    /// The icon for a camera, sized for a list cell.
    static func image(for model: String?, pointSize: CGFloat = 34) -> UIImage {
        image(style: style(for: model), pointSize: pointSize)
    }

    private static let cache = NSCache<NSString, UIImage>()

    static func image(style: Style, pointSize: CGFloat) -> UIImage {
        let key = "\(style)-\(pointSize)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        // 64 × 44 design grid.
        let scale = pointSize / 44
        let size = CGSize(width: 64 * scale, height: 44 * scale)
        let image = UIGraphicsImageRenderer(size: size).image { renderer in
            let context = renderer.cgContext
            context.scaleBy(x: scale, y: scale)
            draw(style, in: context)
        }.withRenderingMode(.alwaysTemplate)
        cache.setObject(image, forKey: key)
        return image
    }

    // MARK: Drawing

    private static func draw(_ style: Style, in context: CGContext) {
        UIColor.black.setFill()
        let body: CGRect
        var lensCenter: CGPoint
        var lensRadius: CGFloat
        var window: CGRect?

        switch style {
        case .rangefinder(let fixedLens):
            body = CGRect(x: 4, y: 10, width: 56, height: 30)
            fill(body, radius: 4)
            fill(CGRect(x: 12, y: 7, width: 9, height: 4), radius: 1)       // shutter dial
            fill(CGRect(x: 27, y: 8, width: 10, height: 3), radius: 1)      // hot shoe
            window = CGRect(x: 44, y: 14, width: 11, height: 7)
            lensCenter = CGPoint(x: 28, y: 27)
            lensRadius = fixedLens ? 9 : 11.5
        case .slr:
            body = CGRect(x: 4, y: 13, width: 56, height: 27)
            fill(body, radius: 4)
            hump(center: 32, top: 4, base: 13, topWidth: 14, baseWidth: 24)
            fill(CGRect(x: 8, y: 9, width: 9, height: 5), radius: 1.5)      // dials
            fill(CGRect(x: 47, y: 9, width: 9, height: 5), radius: 1.5)
            grip(x: 4, top: 15, bottom: 40)
            lensCenter = CGPoint(x: 32, y: 27)
            lensRadius = 11.5
        case .mediumFormat:
            body = CGRect(x: 2, y: 13, width: 60, height: 29)
            fill(body, radius: 4)
            hump(center: 32, top: 2, base: 13, topWidth: 18, baseWidth: 30)
            fill(CGRect(x: 6, y: 9, width: 10, height: 5), radius: 1.5)
            grip(x: 2, top: 14, bottom: 42, depth: 5)
            lensCenter = CGPoint(x: 33, y: 28)
            lensRadius = 13
        case .flat:
            body = CGRect(x: 4, y: 11, width: 56, height: 29)
            fill(body, radius: 5)
            fill(CGRect(x: 10, y: 8, width: 8, height: 4), radius: 1.5)
            fill(CGRect(x: 40, y: 8, width: 12, height: 4), radius: 1.5)    // pop-up flash
            lensCenter = CGPoint(x: 32, y: 26)
            lensRadius = 11
        case .compact:
            body = CGRect(x: 8, y: 12, width: 48, height: 26)
            fill(body, radius: 5)
            fill(CGRect(x: 14, y: 9, width: 7, height: 4), radius: 1.5)
            window = CGRect(x: 43, y: 16, width: 8, height: 5)
            lensCenter = CGPoint(x: 30, y: 25)
            lensRadius = 8
        case .bridge:
            body = CGRect(x: 4, y: 14, width: 56, height: 26)
            fill(body, radius: 5)
            hump(center: 33, top: 5, base: 14, topWidth: 13, baseWidth: 22)
            grip(x: 4, top: 14, bottom: 40, depth: 6)
            lensCenter = CGPoint(x: 34, y: 27)
            lensRadius = 12.5
        }

        // Punch out the finder window and the lens ring, then fill the glass.
        context.setBlendMode(.clear)
        if let window { fill(window, radius: 1.5) }
        UIBezierPath(arcCenter: lensCenter, radius: lensRadius - 2, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
        context.setBlendMode(.normal)
        UIBezierPath(arcCenter: lensCenter, radius: lensRadius - 4, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
        // A small reflection on the glass.
        context.setBlendMode(.clear)
        let glint = CGRect(x: lensCenter.x - lensRadius * 0.45, y: lensCenter.y - lensRadius * 0.45, width: lensRadius * 0.32, height: lensRadius * 0.32)
        UIBezierPath(ovalIn: glint).fill()
        context.setBlendMode(.normal)
        _ = body
    }

    private static func fill(_ rect: CGRect, radius: CGFloat) {
        UIBezierPath(roundedRect: rect, cornerRadius: radius).fill()
    }

    private static func hump(center: CGFloat, top: CGFloat, base: CGFloat, topWidth: CGFloat, baseWidth: CGFloat) {
        let path = UIBezierPath()
        path.move(to: CGPoint(x: center - baseWidth / 2, y: base + 1))
        path.addLine(to: CGPoint(x: center - topWidth / 2, y: top + 1.5))
        path.addQuadCurve(to: CGPoint(x: center - topWidth / 2 + 2, y: top), controlPoint: CGPoint(x: center - topWidth / 2, y: top))
        path.addLine(to: CGPoint(x: center + topWidth / 2 - 2, y: top))
        path.addQuadCurve(to: CGPoint(x: center + topWidth / 2, y: top + 1.5), controlPoint: CGPoint(x: center + topWidth / 2, y: top))
        path.addLine(to: CGPoint(x: center + baseWidth / 2, y: base + 1))
        path.close()
        path.fill()
    }

    /// Hand grip bulging out of the body's left edge (camera's right side).
    private static func grip(x: CGFloat, top: CGFloat, bottom: CGFloat, depth: CGFloat = 3.5) {
        let path = UIBezierPath()
        path.move(to: CGPoint(x: x + 4, y: top))
        path.addCurve(to: CGPoint(x: x + 4, y: bottom),
                      controlPoint1: CGPoint(x: x - depth, y: top + 2),
                      controlPoint2: CGPoint(x: x - depth, y: bottom - 1))
        path.close()
        path.fill()
        UIBezierPath(roundedRect: CGRect(x: x, y: top, width: 13, height: bottom - top), cornerRadius: 4).fill()
    }
}

#if DEBUG
/// `-KokoDebugScreen glyphs`: every body style with sample models.
final class CameraGlyphPreviewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        title = "Camera icons"
        let samples = ["X100VI", "X-Pro3", "X-E5", "X-T5", "X-S20", "X-H2S", "GFX100 II", "GFX 50R", "X-M5", "X-A7", "XF10", "X30", "X-S1", "GFX100RF"]
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let colors: [UIColor] = [.systemGreen, .label, .systemOrange, .tintColor]
        for (index, model) in samples.enumerated() {
            let image = UIImageView(image: CameraGlyph.image(for: model, pointSize: 40))
            image.tintColor = colors[index % colors.count]
            let label = UILabel()
            label.text = "\(model)  ·  \(CameraGlyph.style(for: model))"
            label.font = .preferredFont(forTextStyle: .subheadline)
            let row = UIStackView(arrangedSubviews: [image, label])
            row.spacing = 16
            row.alignment = .center
            stack.addArrangedSubview(row)
        }
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
        ])
    }
}
#endif
