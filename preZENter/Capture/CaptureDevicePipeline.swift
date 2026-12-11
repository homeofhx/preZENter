import Cocoa
import AVFoundation

final class CaptureDevicePipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {

    struct Activation: Equatable {
        let uniqueID: String
        let presentationID: UInt64
    }

    var onDeviceLost: ((Activation) -> Void)?
    var onVideoFrame: ((CMSampleBuffer, Activation) -> Void)?

    private let sessionQueue: DispatchQueue
    private let stateLock = NSLock()

    private var requestedActivation: Activation?
    private var requestedWarmDeviceIDs = Set<String>()

    // Accessed on the session queue.
    private var sessions: [String: DeviceCaptureSession] = [:]
    private var presentingActivation: Activation?
    private var lastActivatedDeviceID: String?
    private var keepsDevicesActive = false
    private var outputVolume: Float = 1
    private var isAudioMuted = false
    private var usesMonoAudioOutput = false

    // Accessed on the main queue alongside the video output delegate.
    private var videoPreview: (output: AVCaptureVideoDataOutput, activation: Activation)?

    init(queueLabel: String) {
        sessionQueue = DispatchQueue(label: queueLabel)
        super.init()
    }

    func activate(uniqueID: String, presentationID: UInt64) {
        let activation = Activation(uniqueID: uniqueID, presentationID: presentationID)
        replaceRequestedActivation(with: activation)

        sessionQueue.async { [weak self] in
            guard let self = self, self.isRequested(activation) else { return }

            if !self.keepsDevicesActive, let previousDeviceID = self.lastActivatedDeviceID,
               previousDeviceID != uniqueID {
                self.sessions.removeValue(forKey: previousDeviceID)?.stop()
            }
            self.lastActivatedDeviceID = uniqueID
            guard let session = self.runningSession(for: uniqueID) else {
                self.reportDeviceLost(activation)
                return
            }
            self.startPresenting(session, activation: activation)
        }
    }

    func updateConnectedDevices(_ connectedDeviceIDs: Set<String>, keepsActive: Bool) {
        stateLock.lock()
        requestedWarmDeviceIDs = keepsActive ? connectedDeviceIDs : []
        stateLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.keepsDevicesActive && !keepsActive { self.lastActivatedDeviceID = self.currentActivation()?.uniqueID }
            self.keepsDevicesActive = keepsActive

            for uniqueID in self.sessions.keys
                where !connectedDeviceIDs.contains(uniqueID) || (!keepsActive && uniqueID != self.lastActivatedDeviceID) {
                self.sessions.removeValue(forKey: uniqueID)?.stop()
            }
            guard keepsActive else { return }

            for uniqueID in connectedDeviceIDs where self.sessions[uniqueID]?.isRunning != true {
                guard self.needsRunningSession(for: uniqueID),
                      let session = self.runningSession(for: uniqueID) else { continue }
                if let activation = self.presentingActivation, activation.uniqueID == uniqueID {
                    self.startPresenting(session, activation: activation)
                }
            }
        }
    }

    func deactivate() {
        videoPreview = nil
        guard let activation = replaceRequestedActivation(with: nil) else { return }

        sessionQueue.async { [weak self] in
            guard let self = self, self.presentingActivation == activation else { return }
            self.presentingActivation = nil
            self.sessions[activation.uniqueID]?.stopPresenting()
        }
    }

    func shutdown() {
        videoPreview = nil
        stateLock.lock()
        requestedActivation = nil
        requestedWarmDeviceIDs.removeAll()
        stateLock.unlock()
        sessionQueue.async {
            self.presentingActivation = nil
            self.sessions.values.forEach { $0.stop() }
            self.sessions.removeAll()
        }
    }

    func updateAudioConfiguration(volume: Float, isMuted: Bool, usesMonoOutput: Bool) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.outputVolume = max(0, min(volume, 1))
            self.isAudioMuted = isMuted
            self.usesMonoAudioOutput = usesMonoOutput
            if let activation = self.presentingActivation, self.isRequested(activation),
               let session = self.sessions[activation.uniqueID] {
                self.applyAudioOutput(to: session)
            }
        }
    }

    private func runningSession(for uniqueID: String) -> DeviceCaptureSession? {
        if let session = sessions[uniqueID], session.isRunning { return session }
        sessions.removeValue(forKey: uniqueID)?.stop()
        guard let device = AVCaptureDevice(uniqueID: uniqueID), device.isConnected,
              let session = DeviceCaptureSession(device: device), needsRunningSession(for: uniqueID) else { return nil }
        session.start()
        guard session.isRunning else {
            session.stop()
            return nil
        }
        sessions[uniqueID] = session
        return session
    }

    private func startPresenting(_ session: DeviceCaptureSession, activation: Activation) {
        guard isRequested(activation) else { return }
        presentingActivation = activation
        applyAudioOutput(to: session)
        let output = session.videoDataOutput
        output.setSampleBufferDelegate(self, queue: .main)
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isRequested(activation) else { return }
            self.videoPreview = (output, activation)
        }
    }

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let preview = videoPreview, preview.output === output,
              isRequested(preview.activation),
              CMSampleBufferGetImageBuffer(sampleBuffer) != nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0,
              let attachment = CFArrayGetValueAtIndex(attachments, 0) else { return }

        // Live previews display the latest frame without waiting on its capture timestamp
        let frameAttachments = Unmanaged<CFMutableDictionary>.fromOpaque(attachment).takeUnretainedValue()
        CFDictionarySetValue(frameAttachments,
                             Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        onVideoFrame?(sampleBuffer, preview.activation)
    }

    private func reportDeviceLost(_ activation: Activation) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isRequested(activation) else { return }
            self.deactivate()
            self.onDeviceLost?(activation)
        }
    }

    @discardableResult
    private func replaceRequestedActivation(with activation: Activation?) -> Activation? {
        stateLock.lock()
        let oldActivation = requestedActivation
        requestedActivation = activation
        stateLock.unlock()
        return oldActivation
    }

    private func isRequested(_ activation: Activation) -> Bool {
        return currentActivation() == activation
    }

    private func currentActivation() -> Activation? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return requestedActivation
    }

    private func needsRunningSession(for uniqueID: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return requestedActivation?.uniqueID == uniqueID || requestedWarmDeviceIDs.contains(uniqueID)
    }

    private func applyAudioOutput(to session: DeviceCaptureSession) {
        session.setAudioOutput(volume: isAudioMuted ? 0 : outputVolume, usesMonoOutput: usesMonoAudioOutput)
    }

}

private final class DeviceCaptureSession {

    let videoDataOutput = AVCaptureVideoDataOutput()
    var isRunning: Bool { return device.isConnected && session.isRunning }

    private let device: AVCaptureDevice
    private let session = AVCaptureSession()
    private let audioPreviewOutput = AVCaptureAudioPreviewOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()
    private var monoAudioPreview: MonoAudioPreview?
    private var playsMonoAudio = false

    init?(device: AVCaptureDevice) {
        self.device = device
        guard let input = try? AVCaptureDeviceInput(device: device) else { return nil }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { return nil }
        session.addInput(input)

        if !device.hasMediaType(.muxed),
           let audioDevice = CaptureDeviceDiscovery.matchingAudioDevice(for: device),
           let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(audioInput) {
            session.addInput(audioInput)
        }

        guard session.canAddOutput(videoDataOutput) else { return nil }
        videoDataOutput.videoSettings = nil
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        session.addOutput(videoDataOutput)

        audioPreviewOutput.volume = 0
        if session.canAddOutput(audioPreviewOutput) { session.addOutput(audioPreviewOutput) }
        if session.canAddOutput(audioDataOutput) {
            session.addOutput(audioDataOutput)
            monoAudioPreview = MonoAudioPreview()
        }
        if device.supportsSessionPreset(.high) { session.sessionPreset = .high }
    }

    func start() {
        session.startRunning()
    }

    func stopPresenting() {
        videoDataOutput.setSampleBufferDelegate(nil, queue: nil)
        setAudioOutput(volume: 0, usesMonoOutput: false)
    }

    func stop() {
        stopPresenting()
        session.stopRunning()
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.commitConfiguration()
    }

    func setAudioOutput(volume: Float, usesMonoOutput: Bool) {
        let rendersMonoAudio = usesMonoOutput && monoAudioPreview != nil
        audioPreviewOutput.volume = rendersMonoAudio ? 0 : volume
        let shouldPlayMonoAudio = rendersMonoAudio && volume > 0
        if shouldPlayMonoAudio != playsMonoAudio {
            if shouldPlayMonoAudio {
                monoAudioPreview?.attach(to: audioDataOutput)
            } else {
                audioDataOutput.setSampleBufferDelegate(nil, queue: nil)
            }
            playsMonoAudio = shouldPlayMonoAudio
        }
        monoAudioPreview?.configure(isActive: shouldPlayMonoAudio, volume: volume)
    }

}

private final class MonoAudioPreview: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {

    private let queue = DispatchQueue(label: "com.prezenter.capture.mono-audio")
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var inputFormat: AVAudioFormat?
    private var monoFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var isActive = false
    private var volume: Float = 1

    override init() {
        super.init()
        engine.attach(player)
    }

    func attach(to output: AVCaptureAudioDataOutput) {
        output.setSampleBufferDelegate(self, queue: queue)
    }

    func configure(isActive: Bool, volume: Float) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isActive = isActive
            self.volume = volume
            self.player.volume = volume
            if !isActive { self.stopPlayback() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard isActive,
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription),
              let format = AVAudioFormat(streamDescription: streamDescription),
              let inputBuffer = makePCMBuffer(from: sampleBuffer, format: format) else { return }

        if inputFormat?.isEqual(format) != true || converter == nil {
            guard configureEngine(inputFormat: format) else { return }
        } else if !startPlaybackIfNeeded() {
            return
        }

        guard let monoFormat = monoFormat,
              let converter = converter,
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat,
                                                  frameCapacity: inputBuffer.frameCapacity) else { return }
        do {
            try converter.convert(to: outputBuffer, from: inputBuffer)
            player.scheduleBuffer(outputBuffer)
        } catch {
            return
        }
    }

    private func makePCMBuffer(from sampleBuffer: CMSampleBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return nil }

        let sourceBufferList = AudioBufferList.allocate(maximumBuffers: max(Int(format.channelCount), 1))
        defer { sourceBufferList.unsafeMutablePointer.deallocate() }
        var retainedBlockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: sourceBufferList.unsafeMutablePointer,
            bufferListSize: AudioBufferList.sizeInBytes(maximumBuffers: max(Int(format.channelCount), 1)),
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &retainedBlockBuffer)
        guard status == noErr else { return nil }

        pcmBuffer.frameLength = frameCount
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
        guard sourceBufferList.count == destinationBuffers.count else { return nil }
        for index in 0..<sourceBufferList.count {
            let source = sourceBufferList[index]
            guard let sourceData = source.mData,
                  let destinationData = destinationBuffers[index].mData else { return nil }
            let byteCount = min(Int(source.mDataByteSize), Int(destinationBuffers[index].mDataByteSize))
            memcpy(destinationData, sourceData, byteCount)
            destinationBuffers[index].mDataByteSize = UInt32(byteCount)
        }
        return pcmBuffer
    }

    private func configureEngine(inputFormat: AVAudioFormat) -> Bool {
        guard let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: inputFormat.sampleRate,
                                             channels: 1,
                                             interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: monoFormat) else { return false }

        stopPlayback()
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: monoFormat)
        self.inputFormat = inputFormat
        self.monoFormat = monoFormat
        self.converter = converter
        return startPlaybackIfNeeded()
    }

    private func startPlaybackIfNeeded() -> Bool {
        guard isActive else { return false }
        player.volume = volume
        do {
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            if !player.isPlaying { player.play() }
            return true
        } catch {
            return false
        }
    }

    private func stopPlayback() {
        player.stop()
        engine.stop()
        engine.reset()
    }

}
