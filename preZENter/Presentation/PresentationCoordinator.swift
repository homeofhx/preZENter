import Cocoa
import AVFoundation

final class PresentationCoordinator {

    private enum DisplayedContent {
        case idle
        case waitingForCapture
        case image(NSImage)
        case videoFrame(CMSampleBuffer)
    }

    var onSourceLost: ((ContentSource) -> Void)?
    var onPresentedSourceChanged: ((ContentSource?) -> Void)?
    private(set) var liveWindows: [LiveWindow] = []

    private let desktopCapture = DesktopCaptureController()
    private let videoDevicePipeline = CaptureDevicePipeline(queueLabel: "com.prezenter.capture.video-device")
    private let iOSDevicePipeline = CaptureDevicePipeline(queueLabel: "com.prezenter.capture.ios-device")

    private var activeSource: ContentSource?
    private var presentedSourceName: String?
    private var displayedContent: DisplayedContent = .idle
    private var presentationID: UInt64 = 0
    private var transitionID: UInt64 = 0
    private var isFadingToBlack = false
    private(set) var isPresenting = false {
        didSet {
            if isPresenting != oldValue { onPresentedSourceChanged?(isPresenting ? activeSource : nil) }
        }
    }
    private var settingsObservers: [NSObjectProtocol] = []

    init() {
        videoDevicePipeline.onDeviceLost = { [weak self] activation in
            self?.captureDeviceWasLost(activation, kind: .videoDevice)
        }
        iOSDevicePipeline.onDeviceLost = { [weak self] activation in
            self?.captureDeviceWasLost(activation, kind: .iOSDevice)
        }
        videoDevicePipeline.onVideoFrame = { [weak self] frame, activation in
            self?.showVideoFrame(frame, presentationID: activation.presentationID)
        }
        iOSDevicePipeline.onVideoFrame = videoDevicePipeline.onVideoFrame
        settingsObservers.append(NotificationCenter.default.addObserver(forName: .captureSettingsDidChange,
                                                                        object: ApplicationSettings.shared,
                                                                        queue: .main) { [weak self] _ in
            self?.restartDesktopCaptureIfNeeded()
        })
        settingsObservers.append(NotificationCenter.default.addObserver(forName: .audioSettingsDidChange,
                                                                        object: ApplicationSettings.shared,
                                                                        queue: .main) { [weak self] _ in
            self?.applyAudioSettings()
        })
        applyAudioSettings()
    }

    deinit {
        settingsObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func addLiveWindow(_ liveWindow: LiveWindow) {
        liveWindows.append(liveWindow)
        liveWindow.setPresentedSourceName(presentedSourceName)
        liveWindow.clearContent()
        displayContent(in: liveWindow)
        if isFadingToBlack { liveWindow.setFadeOpacity(1) }
        updatePresentationStatus()
    }

    func removeLiveWindow(_ window: NSWindow) {
        liveWindows.removeAll { $0.window === window }
        updatePresentationStatus()
    }

    func updateConnectedCaptureDevices(in catalog: ContentSourceCatalog, keepsActive: Bool) {
        videoDevicePipeline.updateConnectedDevices(Set(catalog.videoDevices.map { $0.uniqueID }), keepsActive: keepsActive)
        iOSDevicePipeline.updateConnectedDevices(Set(catalog.iOSDevices.map { $0.uniqueID }), keepsActive: keepsActive)
    }

    func transition(to source: ContentSource?, sourceName: String?) {
        transitionID &+= 1
        let currentTransitionID = transitionID
        liveWindows.forEach { $0.cancelFadeAnimation() }

        let settings = ApplicationSettings.shared
        let duration = settings.transitionDuration
        guard !liveWindows.isEmpty, settings.fadesBetweenContents, duration > 0 else {
            isFadingToBlack = false
            liveWindows.forEach { $0.setFadeOpacity(0) }
            switchContent(to: source, sourceName: sourceName)
            return
        }

        isFadingToBlack = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            liveWindows.forEach { $0.setFadeOpacity(1, animated: true) }
        }) { [weak self] in
            guard let self = self, self.transitionID == currentTransitionID else { return }
            self.isFadingToBlack = false
            self.switchContent(to: source, sourceName: sourceName)
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.liveWindows.forEach { $0.setFadeOpacity(0, animated: true) }
            })
        }
    }

    func shutdown() {
        transitionID &+= 1
        resetCapture()
        videoDevicePipeline.shutdown()
        iOSDevicePipeline.shutdown()
    }

    private func switchContent(to source: ContentSource?, sourceName: String?) {
        presentedSourceName = sourceName
        liveWindows.forEach { $0.setPresentedSourceName(sourceName) }
        if let source = source {
            present(source, activatesWindow: true)
        } else {
            resetCapture()
            updateContent(.idle)
        }
    }

    private func present(_ source: ContentSource, activatesWindow: Bool) {
        resetCapture()
        updateContent(.waitingForCapture)
        activeSource = source
        let currentID = presentationID

        switch source {
        case .applicationWindow, .screen:
            desktopCapture.start(source: source, activatesWindow: activatesWindow, onFrame: { [weak self] image in
                guard let self = self, self.presentationID == currentID else { return }
                self.updateContent(.image(image))
            }, onSourceLost: { [weak self] in
                self?.desktopSourceWasLost(source, presentationID: currentID)
            })
        case .videoDevice(let uniqueID):
            videoDevicePipeline.activate(uniqueID: uniqueID, presentationID: currentID)
        case .iOSDevice(let uniqueID):
            iOSDevicePipeline.activate(uniqueID: uniqueID, presentationID: currentID)
        }
    }

    private func resetCapture() {
        presentationID &+= 1
        activeSource = nil
        desktopCapture.stop()
        videoDevicePipeline.deactivate()
        iOSDevicePipeline.deactivate()
        liveWindows.forEach { $0.clearContent() }
    }

    private func showVideoFrame(_ sampleBuffer: CMSampleBuffer, presentationID: UInt64) {
        guard self.presentationID == presentationID else { return }
        updateContent(.videoFrame(sampleBuffer))
    }

    private func updateContent(_ content: DisplayedContent) {
        displayedContent = content
        liveWindows.forEach { displayContent(in: $0) }
        updatePresentationStatus()
    }

    private func displayContent(in liveWindow: LiveWindow) {
        switch displayedContent {
        case .idle: liveWindow.showIdleScreen()
        case .waitingForCapture: break
        case .image(let image): liveWindow.showImage(image)
        case .videoFrame(let frame): liveWindow.showVideoFrame(frame)
        }
    }

    private func updatePresentationStatus() {
        switch displayedContent {
        case .idle, .waitingForCapture:
            isPresenting = false
        case .image, .videoFrame:
            isPresenting = !liveWindows.isEmpty
        }
    }

    private func desktopSourceWasLost(_ source: ContentSource, presentationID: UInt64) {
        guard self.presentationID == presentationID, activeSource == source else { return }
        onSourceLost?(source)
    }

    private func captureDeviceWasLost(_ activation: CaptureDevicePipeline.Activation, kind: ContentSourceKind) {
        let source: ContentSource
        switch kind {
        case .videoDevice: source = .videoDevice(activation.uniqueID)
        case .iOSDevice: source = .iOSDevice(activation.uniqueID)
        case .applicationWindow, .screen: return
        }

        guard presentationID == activation.presentationID,
              activeSource == source else { return }
        onSourceLost?(source)
    }

    private func restartDesktopCaptureIfNeeded() {
        guard let source = activeSource else { return }
        switch source {
        case .applicationWindow, .screen:
            present(source, activatesWindow: false)
        case .videoDevice, .iOSDevice:
            break
        }
    }

    private func applyAudioSettings() {
        let settings = ApplicationSettings.shared
        let volume = Float(settings.outputVolume) / 100
        videoDevicePipeline.updateAudioConfiguration(volume: volume,
                                                     isMuted: settings.mutesVideoDeviceAudio,
                                                     usesMonoOutput: settings.usesMonoAudioOutput)
        iOSDevicePipeline.updateAudioConfiguration(volume: volume,
                                                   isMuted: settings.mutesIOSDeviceAudio,
                                                   usesMonoOutput: settings.usesMonoAudioOutput)
    }

}
