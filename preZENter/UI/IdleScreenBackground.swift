import Cocoa

final class IdleScreenBackgroundSettings {

    enum Mode: String, CaseIterable {
        case off = "Off"
        case color = "Color"
        case gradient = "Gradient"
        case image = "Image"

        fileprivate var opacityKey: String { return "idleScreenBackground\(rawValue)Opacity" }
    }

    enum ImagePlacement: String, CaseIterable {
        case fill = "Fill"
        case fit = "Fit"
        case stretch = "Stretch"
        case center = "Center"
        case tile = "Tile"
    }

    static let shared = IdleScreenBackgroundSettings(
        defaults: .standard,
        imageURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("preZENter", isDirectory: true)
            .appendingPathComponent("Idle Screen Background")
    )

    private enum Key {
        static let mode = "idleScreenBackgroundMode"
        static let color = "idleScreenBackgroundColor"
        static let gradientStart = "idleScreenBackgroundGradientStart"
        static let gradientEnd = "idleScreenBackgroundGradientEnd"
        static let gradientAngle = "idleScreenBackgroundGradientAngle"
        static let imagePlacement = "idleScreenBackgroundImagePlacement"
    }

    private let defaults: UserDefaults
    private let imageURL: URL
    private(set) var image: NSImage?

    init(defaults: UserDefaults, imageURL: URL) {
        self.defaults = defaults
        self.imageURL = imageURL
        defaults.register(defaults: [Key.mode: Mode.off.rawValue,
                                     Key.color: [100.0 / 255, 100.0 / 255, 100.0 / 255],
                                     Key.gradientStart: [7.0 / 255, 7.0 / 255, 7.0 / 255],
                                     Key.gradientEnd: [43.0 / 255, 43.0 / 255, 43.0 / 255],
                                     Key.gradientAngle: 0,
                                     Key.imagePlacement: ImagePlacement.fill.rawValue,
                                     Mode.color.opacityKey: 100,
                                     Mode.gradient.opacityKey: 100,
                                     Mode.image.opacityKey: 100])
        if let data = try? Data(contentsOf: imageURL) { image = NSImage(data: data) }
    }

    var mode: Mode {
        get { return Mode(rawValue: defaults.string(forKey: Key.mode) ?? "") ?? .off }
        set { set(newValue.rawValue, forKey: Key.mode) }
    }

    var color: NSColor {
        get { return color(forKey: Key.color) }
        set { setColor(newValue, forKey: Key.color) }
    }

    var gradientStart: NSColor {
        get { return color(forKey: Key.gradientStart) }
        set { setColor(newValue, forKey: Key.gradientStart) }
    }

    var gradientEnd: NSColor {
        get { return color(forKey: Key.gradientEnd) }
        set { setColor(newValue, forKey: Key.gradientEnd) }
    }

    var gradientAngle: Int {
        get { return defaults.integer(forKey: Key.gradientAngle) }
        set { set(max(0, min(359, newValue)), forKey: Key.gradientAngle) }
    }

    var opacity: Int {
        get { return mode == .off ? 100 : defaults.integer(forKey: mode.opacityKey) }
        set {
            guard mode != .off else { return }
            set(max(0, min(100, newValue)), forKey: mode.opacityKey)
        }
    }

    var imagePlacement: ImagePlacement {
        get { return ImagePlacement(rawValue: defaults.string(forKey: Key.imagePlacement) ?? "") ?? .fill }
        set { set(newValue.rawValue, forKey: Key.imagePlacement) }
    }

    func resetAppearance() {
        switch mode {
        case .off: return
        case .color:
            defaults.removeObject(forKey: Key.color)
        case .gradient:
            defaults.removeObject(forKey: Key.gradientStart)
            defaults.removeObject(forKey: Key.gradientEnd)
            defaults.removeObject(forKey: Key.gradientAngle)
        case .image:
            break
        }
        defaults.removeObject(forKey: mode.opacityKey)
        notifyChange()
    }

    func importImage(from url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let image = NSImage(data: data), image.isValid,
              image.size.width > 0, image.size.height > 0 else {
            throw UnsupportedImage()
        }
        try FileManager.default.createDirectory(at: imageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: imageURL, options: .atomic)
        self.image = image
        notifyChange()
    }

    func removeImage() throws {
        do {
            try FileManager.default.removeItem(at: imageURL)
        } catch CocoaError.fileNoSuchFile {}   // File may already have been removed
        image = nil
        notifyChange()
    }

    private struct UnsupportedImage: LocalizedError {
        var errorDescription: String? { return "The selected file couldn’t be opened as an image." }
    }

    private func color(forKey key: String) -> NSColor {
        guard let components = defaults.array(forKey: key) as? [Double], components.count == 3 else { return .black }
        return NSColor(srgbRed: CGFloat(components[0]), green: CGFloat(components[1]), blue: CGFloat(components[2]), alpha: 1)
    }

    private func setColor(_ color: NSColor, forKey key: String) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return }
        set([Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent)], forKey: key)
    }

    private func set<Value: Equatable>(_ value: Value, forKey key: String) {
        guard (defaults.object(forKey: key) as? Value) != value else { return }
        defaults.set(value, forKey: key)
        notifyChange()
    }

    private func notifyChange() {
        NotificationCenter.default.post(name: .idleScreenSettingsDidChange, object: nil)
    }

    func draw(in bounds: NSRect) {
        NSColor.black.setFill()
        bounds.fill()

        let alpha = CGFloat(opacity) / 100
        guard alpha > 0 else { return }
        switch mode {
        case .off:
            break
        case .color:
            color.withAlphaComponent(alpha).setFill()
            bounds.fill(using: .sourceOver)
        case .gradient:
            let colors = [gradientStart.withAlphaComponent(alpha), gradientEnd.withAlphaComponent(alpha)]
            let gradient = NSGradient(colors: colors, atLocations: nil, colorSpace: .sRGB)
            let drawingAngle = (270 - gradientAngle + 360) % 360
            gradient?.draw(in: bounds, angle: CGFloat(drawingAngle))
        case .image:
            if let image = image { drawImage(image, in: bounds, opacity: alpha) }
        }
    }

    private func drawImage(_ image: NSImage, in bounds: NSRect, opacity: CGFloat) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds)

        let size = image.size
        switch imagePlacement {
        case .tile:
            guard let tile = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            context.setAlpha(opacity)
            context.draw(tile, in: NSRect(origin: bounds.origin, size: size), byTiling: true)
        case .stretch:
            image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: opacity)
        case .fill, .fit, .center:
            let widthScale = bounds.width / size.width
            let heightScale = bounds.height / size.height
            let scale: CGFloat
            switch imagePlacement {
            case .fill: scale = max(widthScale, heightScale)
            case .fit: scale = min(widthScale, heightScale)
            default: scale = 1
            }
            let width = size.width * scale
            let height = size.height * scale
            let destination = NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                                     width: width, height: height)
            image.draw(in: destination, from: .zero, operation: .sourceOver, fraction: opacity)
        }
    }

}
