import Cocoa
import AVFoundation

final class LiveWindow: NSWindowController {

    private var imageView: NSImageView!
    private var capturePreview: CapturePreviewView!
    private var idleView: NSImageView!
    private let idleScreen = IdleScreen()
    private var sourceNameLabel: NSTextField!
    private var fadeOverlay: NSView!
    private var presentedSourceName = ""
    private var idleScreenTimer: Timer?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var titleBarTrackingArea: NSTrackingArea?
    private var usesSystemManagedFullScreenTitleBar = false
    private weak var titleBarTrackingView: NSView?

    convenience init() {
        let liveWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 576),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                                  backing: .buffered,
                                  defer: false)
        liveWindow.title = "preZENter - Live Window"
        liveWindow.center()
        liveWindow.backgroundColor = .black
        liveWindow.isReleasedWhenClosed = false
        self.init(window: liveWindow)
        setTitleBarVisible(false)

        guard let contentView = liveWindow.contentView else { return }
        configureTitleBarTracking(contentView: contentView)

        imageView = NSImageView(frame: contentView.bounds)
        imageView.autoresizingMask = [.width, .height]
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        contentView.addSubview(imageView)

        capturePreview = CapturePreviewView(frame: contentView.bounds)
        capturePreview.autoresizingMask = [.width, .height]
        capturePreview.isHidden = true
        contentView.addSubview(capturePreview)

        idleView = NSImageView(frame: contentView.bounds)
        idleView.autoresizingMask = [.width, .height]
        idleView.imageScaling = .scaleProportionallyUpOrDown
        idleView.wantsLayer = true
        contentView.addSubview(idleView)

        sourceNameLabel = NSTextField(labelWithString: "")
        sourceNameLabel.textColor = .white
        sourceNameLabel.maximumNumberOfLines = 1
        sourceNameLabel.cell?.lineBreakMode = .byTruncatingTail
        sourceNameLabel.cell?.usesSingleLineMode = true
        let textShadow = NSShadow()
        textShadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
        textShadow.shadowBlurRadius = 3
        textShadow.shadowOffset = NSSize(width: 0, height: -1)
        sourceNameLabel.shadow = textShadow
        sourceNameLabel.isHidden = true
        contentView.addSubview(sourceNameLabel)

        fadeOverlay = NSView(frame: contentView.bounds)
        fadeOverlay.autoresizingMask = [.width, .height]
        fadeOverlay.wantsLayer = true
        fadeOverlay.layer?.backgroundColor = NSColor.black.cgColor
        fadeOverlay.alphaValue = 0
        contentView.addSubview(fadeOverlay)

        updateLiveWindowText()
        registerLifecycleObservers()
    }

    deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        idleScreenTimer?.invalidate()
        if let trackingArea = titleBarTrackingArea { titleBarTrackingView?.removeTrackingArea(trackingArea) }
    }

    override func mouseEntered(with event: NSEvent) {
        setTitleBarVisible(true)
    }

    override func mouseExited(with event: NSEvent) {
        setTitleBarVisible(false)
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        updateTitleBarVisibilityForCurrentMouseLocation()
    }

    func clearContent() {
        hideIdleScreenTimer()
        idleView.isHidden = true
        imageView.image = nil
        if !capturePreview.isHidden {
            capturePreview.isHidden = true
            capturePreview.clear()
        }
    }

    func setPresentedSourceName(_ name: String?) {
        presentedSourceName = name ?? ""
        updateLiveWindowText()
    }

    func showImage(_ image: NSImage) {
        imageView.image = image
    }

    func showVideoFrame(_ sampleBuffer: CMSampleBuffer) {
        capturePreview.isHidden = false
        capturePreview.display(sampleBuffer)
    }

    func showIdleScreen() {
        refreshIdleScreenContents()
        idleView.isHidden = false
        updateIdleScreenTimerVisibility()
    }

    func cancelFadeAnimation() {
        fadeOverlay.layer?.removeAllAnimations()
    }

    func setFadeOpacity(_ opacity: CGFloat, animated: Bool = false) {
        let overlay = animated ? fadeOverlay.animator() : fadeOverlay
        overlay?.alphaValue = opacity
    }

    func refreshIdleScreenContents() {
        guard let size = window?.contentView?.bounds.size,
              size.width > 0,
              size.height > 0 else { return }
        idleView.image = idleScreen.renderIdleScreenContents(for: size)
    }

    private func configureTitleBarTracking(contentView: NSView) {
        let trackingArea = NSTrackingArea(rect: .zero,
                                          options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                          owner: self,
                                          userInfo: nil)
        let trackingView = contentView.superview ?? contentView
        trackingView.addTrackingArea(trackingArea)
        titleBarTrackingArea = trackingArea
        titleBarTrackingView = trackingView
    }

    private func registerLifecycleObservers() {
        lifecycleObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willEnterFullScreenNotification,
            object: window,
            queue: .main) { [weak self] _ in
                guard let self = self else { return }
                self.usesSystemManagedFullScreenTitleBar = true
                self.setTitleBarVisible(true)
        })
        lifecycleObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didEnterFullScreenNotification,
            object: window,
            queue: .main) { [weak self] _ in
                guard let self = self else { return }
                self.usesSystemManagedFullScreenTitleBar = true
                self.setTitleBarVisible(true)
        })
        lifecycleObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: window,
            queue: .main) { [weak self] _ in
                guard let self = self else { return }
                self.usesSystemManagedFullScreenTitleBar = false
                self.updateTitleBarVisibilityForCurrentMouseLocation()
        })
        lifecycleObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main) { [weak self] _ in
                guard let self = self else { return }
                if !self.idleView.isHidden { self.refreshIdleScreenContents() }
                self.layoutLiveWindowText()
        })
        lifecycleObservers.append(NotificationCenter.default.addObserver(
            forName: .idleScreenSettingsDidChange,
            object: nil,
            queue: .main) { [weak self] _ in
                guard let self = self else { return }
                self.idleScreen.invalidateBackground()
                guard !self.idleView.isHidden else { return }
                self.refreshIdleScreenContents()
                self.updateIdleScreenTimerVisibility()
        })
        lifecycleObservers.append(NotificationCenter.default.addObserver(
            forName: .liveWindowTextSettingsDidChange,
            object: nil,
            queue: .main) { [weak self] _ in
            self?.updateLiveWindowText()
        })
    }

    private func updateLiveWindowText() {
        guard sourceNameLabel != nil else { return }
        let settings = LiveWindowTextSettings.shared
        let text: String
        if settings.showsPresentedSourceName {
            text = presentedSourceName
        } else if settings.showsCustomText {
            text = settings.customText
        } else {
            text = ""
        }

        sourceNameLabel.stringValue = text
        sourceNameLabel.font = .systemFont(ofSize: settings.fontSize, weight: .semibold)
        sourceNameLabel.isHidden = text.isEmpty
        layoutLiveWindowText()
    }

    private func layoutLiveWindowText() {
        guard let contentView = window?.contentView,
              sourceNameLabel != nil,
              !sourceNameLabel.isHidden else { return }

        let settings = LiveWindowTextSettings.shared
        let gap: CGFloat = 16
        let maximumWidth = max(contentView.bounds.width - gap * 2, 1)
        let fittingSize = sourceNameLabel.fittingSize
        let labelSize = NSSize(width: min(ceil(fittingSize.width), maximumWidth), height: ceil(fittingSize.height))
        let origin: NSPoint
        switch settings.position {
        case .topLeft:
            origin = NSPoint(x: gap, y: contentView.bounds.height - gap - labelSize.height)
        case .topRight:
            origin = NSPoint(x: contentView.bounds.width - gap - labelSize.width,
                             y: contentView.bounds.height - gap - labelSize.height)
        case .bottomLeft:
            origin = NSPoint(x: gap, y: gap)
        case .bottomRight:
            origin = NSPoint(x: contentView.bounds.width - gap - labelSize.width, y: gap)
        }
        sourceNameLabel.frame = NSRect(origin: origin, size: labelSize)
    }

    private func updateTitleBarVisibilityForCurrentMouseLocation() {
        guard let liveWindow = window else { return }
        setTitleBarVisible(liveWindow.frame.contains(NSEvent.mouseLocation))
    }

    private func setTitleBarVisible(_ isVisible: Bool) {
        guard let liveWindow = window else { return }

        let isFullScreen = usesSystemManagedFullScreenTitleBar || liveWindow.styleMask.contains(.fullScreen)
        if isFullScreen {
            liveWindow.titleVisibility = .visible
            liveWindow.titlebarAppearsTransparent = false
            setStandardWindowButtonsHidden(false, in: liveWindow)
            return
        }

        liveWindow.titleVisibility = isVisible ? .visible : .hidden
        liveWindow.titlebarAppearsTransparent = !isVisible
        setStandardWindowButtonsHidden(!isVisible, in: liveWindow)
    }

    private func setStandardWindowButtonsHidden(_ isHidden: Bool, in window: NSWindow) {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].forEach {
            window.standardWindowButton($0)?.isHidden = isHidden
        }
    }

    private func updateIdleScreenTimerVisibility() {
        IdleScreenSettings.shared.showTime ? showIdleScreenTimer() : hideIdleScreenTimer()
    }

    private func showIdleScreenTimer() {
        guard idleScreenTimer == nil else { return }
        idleScreenTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshIdleScreenContents()
        }

        if let timer = idleScreenTimer { RunLoop.current.add(timer, forMode: .common) }
    }

    private func hideIdleScreenTimer() {
        idleScreenTimer?.invalidate()
        idleScreenTimer = nil
    }

}

private final class CapturePreviewView: NSView {

    private let previewLayer = AVSampleBufferDisplayLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        previewLayer.videoGravity = .resizeAspect
        return previewLayer
    }

    func display(_ sampleBuffer: CMSampleBuffer) {
        if #available(macOS 14.0, *) {
            let renderer = previewLayer.sampleBufferRenderer
            if renderer.status == .failed { renderer.flush() }
            if renderer.isReadyForMoreMediaData { renderer.enqueue(sampleBuffer) }
        } else {
            if previewLayer.status == .failed { previewLayer.flush() }
            if previewLayer.isReadyForMoreMediaData { previewLayer.enqueue(sampleBuffer) }
        }
    }

    func clear() {
        if #available(macOS 14.0, *) {
            previewLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            previewLayer.flushAndRemoveImage()
        }
    }

}
