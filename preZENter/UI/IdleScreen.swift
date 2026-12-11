import Cocoa

final class IdleScreen {

    private var backgroundContrast: BackgroundContrast?

    func invalidateBackground() {
        backgroundContrast = nil
    }

    func renderIdleScreenContents(for size: NSSize, background: IdleScreenBackgroundSettings = .shared) -> NSImage {
        let settings = IdleScreenSettings.shared
        let fontSize = settings.messageFontSize
        let horizontalPadding = min(48, (size.width - 1) / 2)
        let textArea = NSSize(width: size.width - horizontalPadding * 2, height: size.height)
        if backgroundContrast?.size != size { backgroundContrast = BackgroundContrast(size: size, background: background) }

        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        centered.lineBreakMode = .byWordWrapping

        let message = TextBlock(settings.message, font: .systemFont(ofSize: fontSize, weight: .bold),
                                paragraphStyle: centered, availableSize: textArea)
        let canvas = NSImage(size: size)
        canvas.lockFocus()
        defer { canvas.unlockFocus() }
        background.draw(in: NSRect(origin: .zero, size: size))

        if settings.showTime {
            let font = NSFont.monospacedDigitSystemFont(ofSize: max(fontSize * 0.65, 24), weight: .regular)
            let time = TextBlock(DateFormatter.hhmmss.string(from: Date()), font: font,
                                 paragraphStyle: centered, availableSize: textArea)
            let messageOffset = time.height + fontSize * 0.2
            let bottom = (size.height - message.height - messageOffset) / 2
            draw(message, at: bottom + messageOffset, x: horizontalPadding, width: textArea.width)
            draw(time, at: bottom, x: horizontalPadding, width: textArea.width)
        } else {
            draw(message, at: (size.height - message.height) / 2, x: horizontalPadding, width: textArea.width)
        }

        return canvas
    }

    private struct TextBlock {
        static let drawingOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let text: NSMutableAttributedString
        let width: CGFloat
        let height: CGFloat

        init(_ string: String, font: NSFont, paragraphStyle: NSParagraphStyle, availableSize: NSSize) {
            text = NSMutableAttributedString(string: string, attributes: [.font: font, .paragraphStyle: paragraphStyle])
            let measuredSize = text.boundingRect(with: availableSize, options: TextBlock.drawingOptions).size
            width = min(ceil(measuredSize.width), availableSize.width)
            height = ceil(measuredSize.height) + 5
        }
    }

    private func draw(_ block: TextBlock, at y: CGFloat, x: CGFloat, width: CGFloat) {
        let drawingRect = NSRect(x: x, y: y, width: width, height: block.height)
        let textRect = NSRect(x: drawingRect.midX - block.width / 2, y: y, width: block.width, height: block.height)
        let attributes = backgroundContrast?.textAttributes(in: textRect) ?? [.foregroundColor: NSColor.white]
        block.text.addAttributes(attributes, range: NSRange(location: 0, length: block.text.length))
        block.text.draw(with: drawingRect, options: TextBlock.drawingOptions)
    }

    private struct BackgroundContrast {
        let size: NSSize
        private let samples: [Double]
        private static let gridSize = 48
        // Contrast ratio uses linear values rather than encoded sRGB
        private static let linearValues: [Double] = (0...255).map {
            let channel = Double($0) / 255
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }

        init?(size: NSSize, background: IdleScreenBackgroundSettings) {
            self.size = size
            let grid = BackgroundContrast.gridSize
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: grid, height: grid, bitsPerComponent: 8,
                                          bytesPerRow: grid * 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }

            context.scaleBy(x: CGFloat(grid) / size.width, y: CGFloat(grid) / size.height)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            background.draw(in: NSRect(origin: .zero, size: size))
            NSGraphicsContext.restoreGraphicsState()

            let linear = BackgroundContrast.linearValues
            samples = (0..<(grid * grid)).map {
                let offset = $0 * 4
                return 0.2126 * linear[Int(pixels[offset])] + 0.7152 * linear[Int(pixels[offset + 1])]
                     + 0.0722 * linear[Int(pixels[offset + 2])]
            }
        }

        func textAttributes(in rect: NSRect) -> [NSAttributedString.Key: Any] {
            let grid = BackgroundContrast.gridSize
            let left = sampleIndex(rect.minX / size.width)
            let right = sampleIndex(rect.maxX / size.width)
            let top = sampleIndex(1 - rect.maxY / size.height)
            let bottom = sampleIndex(1 - rect.minY / size.height)
            var minimum = 1.0
            var maximum = 0.0
            var total = 0.0

            for row in top...bottom {
                for column in left...right {
                    let luminance = samples[row * grid + column]
                    minimum = min(minimum, luminance)
                    maximum = max(maximum, luminance)
                    total += luminance
                }
            }

            let average = total / Double((right - left + 1) * (bottom - top + 1))
            let usesBlack = (average + 0.05) / 0.05 >= 1.05 / (average + 0.05)
            let weakestContrast = usesBlack ? (minimum + 0.05) / 0.05 : 1.05 / (maximum + 0.05)
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: usesBlack ? NSColor.black : NSColor.white]
            if weakestContrast < 4.5 {
                // Keep the glyphs legible over mixed light and dark areas
                attributes[.strokeColor] = usesBlack ? NSColor.white : NSColor.black
                attributes[.strokeWidth] = -3
            }

            return attributes
        }

        private func sampleIndex(_ fraction: CGFloat) -> Int {
            let grid = BackgroundContrast.gridSize
            return min(grid - 1, max(0, Int(fraction * CGFloat(grid))))
        }
    }

}

// MARK: - Idle Screen settings
class IdleScreenSettings {
    
    static let shared = IdleScreenSettings()
    
    private enum Keys {
        static let message = "idleScreenMessage"
        static let fontSize = "idleScreenFontSize"
        static let showTime = "idleScreenShowTime"
    }
    
    private let defaults = UserDefaults.standard

    private enum Default {
        static let message = "Program about to begin.\nPlease stand by."
        static let fontSize: CGFloat = 85
        static let showTime = false
    }
    
    var message: String { return defaults.string(forKey: Keys.message) ?? Default.message }
    
    var messageFontSize: CGFloat {
        let size = defaults.double(forKey: Keys.fontSize)
        return size > 0 ? max(1, min(CGFloat(size), 500)) : Default.fontSize
    }
    
    var showTime: Bool {
        return defaults.object(forKey: Keys.showTime) == nil ? Default.showTime : defaults.bool(forKey: Keys.showTime)
    }
    
    private init() {}
    
    func updateMessage(_ message: String) {
        guard self.message != message else { return }
        defaults.set(message, forKey: Keys.message)
        notifyChange()
    }
    
    func updateFontSize(_ fontSize: CGFloat) {
        let validatedSize = max(1, min(fontSize, 500))
        guard messageFontSize != validatedSize else { return }
        defaults.set(Double(validatedSize), forKey: Keys.fontSize)
        notifyChange()
    }
    
    func updateShowTime(_ showTime: Bool) {
        guard self.showTime != showTime else { return }
        defaults.set(showTime, forKey: Keys.showTime)
        notifyChange()
    }
    
    private func notifyChange() {
        NotificationCenter.default.post(name: .idleScreenSettingsDidChange, object: nil)
    }
    
    func resetToDefaults() {
        defaults.set(Default.message, forKey: Keys.message)
        defaults.set(Double(Default.fontSize), forKey: Keys.fontSize)
        defaults.set(Default.showTime, forKey: Keys.showTime)
        notifyChange()
    }
    
}

enum LiveWindowTextPosition: Int {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    
    static let all: [LiveWindowTextPosition] = [.topLeft, .topRight, .bottomLeft, .bottomRight]
    
    var title: String {
        switch self {
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        case .bottomLeft: return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        }
    }
}

final class LiveWindowTextSettings {
    
    static let shared = LiveWindowTextSettings()
    
    enum Default {
        static let fontSize: CGFloat = 12
        static let position = LiveWindowTextPosition.bottomRight
    }
    
    private enum Key {
        static let showsPresentedSourceName = "liveWindowShowsPresentedSourceName"
        static let showsCustomText = "liveWindowShowsCustomText"
        static let customText = "liveWindowCustomText"
        static let fontSize = "liveWindowTextFontSize"
        static let position = "liveWindowTextPosition"
    }
    
    private let defaults: UserDefaults
    
    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [Key.showsPresentedSourceName: false,
                                     Key.showsCustomText: false,
                                     Key.customText: "",
                                     Key.fontSize: Double(Default.fontSize),
                                     Key.position: Default.position.rawValue])
        if defaults.bool(forKey: Key.showsPresentedSourceName),
           defaults.bool(forKey: Key.showsCustomText) {
            defaults.set(false, forKey: Key.showsCustomText)
        }
    }
    
    var showsPresentedSourceName: Bool { return defaults.bool(forKey: Key.showsPresentedSourceName) }
    var showsCustomText: Bool { return defaults.bool(forKey: Key.showsCustomText) }
    var customText: String { return defaults.string(forKey: Key.customText) ?? "" }
    var fontSize: CGFloat { return max(1, min(CGFloat(defaults.double(forKey: Key.fontSize)), 500)) }
    var position: LiveWindowTextPosition {
        return LiveWindowTextPosition(rawValue: defaults.integer(forKey: Key.position)) ?? Default.position
    }
    
    func updateShowsPresentedSourceName(_ isEnabled: Bool) {
        guard showsPresentedSourceName != isEnabled || (isEnabled && showsCustomText) else { return }
        defaults.set(isEnabled, forKey: Key.showsPresentedSourceName)
        if isEnabled { defaults.set(false, forKey: Key.showsCustomText) }
        notifyChange()
    }
    
    func updateShowsCustomText(_ isEnabled: Bool) {
        guard showsCustomText != isEnabled || (isEnabled && showsPresentedSourceName) else { return }
        defaults.set(isEnabled, forKey: Key.showsCustomText)
        if isEnabled { defaults.set(false, forKey: Key.showsPresentedSourceName) }
        notifyChange()
    }
    
    func updateCustomText(_ text: String) {
        let singleLineText = text.replacingOccurrences(of: "\n", with: " ")
        guard customText != singleLineText else { return }
        defaults.set(singleLineText, forKey: Key.customText)
        notifyChange()
    }
    
    func updateFontSize(_ fontSize: CGFloat) {
        let validatedSize = max(1, min(fontSize, 500))
        guard self.fontSize != validatedSize else { return }
        defaults.set(Double(validatedSize), forKey: Key.fontSize)
        notifyChange()
    }
    
    func updatePosition(_ position: LiveWindowTextPosition) {
        guard self.position != position else { return }
        defaults.set(position.rawValue, forKey: Key.position)
        notifyChange()
    }
    
    func resetTextAppearance() {
        defaults.set(Double(Default.fontSize), forKey: Key.fontSize)
        defaults.set(Default.position.rawValue, forKey: Key.position)
        notifyChange()
    }
    
    private func notifyChange() {
        NotificationCenter.default.post(name: .liveWindowTextSettingsDidChange, object: nil)
    }

}

// MARK: - Timer formatter

private extension DateFormatter {
    static let hhmmss: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm:ss a"
        return formatter
    }()
}

extension Notification.Name {
    static let idleScreenSettingsDidChange = Notification.Name("idleScreenSettingsDidChange")
    static let liveWindowTextSettingsDidChange = Notification.Name("liveWindowTextSettingsDidChange")
}
