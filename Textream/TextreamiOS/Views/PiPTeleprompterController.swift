@preconcurrency import AVFoundation
@preconcurrency import AVKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Observation
import UIKit
import SwiftUI

@MainActor
@Observable
final class PiPTeleprompterController: NSObject,
    @preconcurrency AVPictureInPictureControllerDelegate,
    @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate
{
    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    private(set) var isPictureInPictureActive = false
    private(set) var isStarting = false
    private(set) var errorMessage: String?

    var onPlaybackChanged: ((Bool) -> Void)?
    var onSkipInterval: ((TimeInterval) -> Void)?

    private let displaySize = CGSize(width: 720, height: 405)
    private let frameRate: Int32 = 15
    private var sampleBufferLayer = AVSampleBufferDisplayLayer()
    private var isReplacingSampleBufferLayer = false
    private let renderer = PiPTeleprompterRenderer()
    private var pipController: AVPictureInPictureController?
    private weak var hostView: UIView?
    private var displayLink: CADisplayLink?
    private var timebase: CMTimebase?
    private var formatDescription: CMVideoFormatDescription?
    private var frameIndex: Int64 = 0
    private var isPlaying = true
    private var pendingPlaybackPause: Task<Void, Never>?
    private var isShuttingDown = false
    // True only after startPictureInPicture() has been handed to AVKit.
    // `isStarting` also covers the first-frame preparation period.
    private var hasPendingAVKitStart = false
    private let diagnosticID = String(UUID().uuidString.prefix(8))
    private var shouldStartPictureInPictureAfterFirstFrame = false
    private var pictureInPictureStartRequestedAt: CFTimeInterval?
    private var lastRendererRecoveryAt: CFTimeInterval = 0
    // Permit one renderer flush while PiP is visible in the background during a system interruption.
    // If rendering resources remain unavailable, wait for interruption end before retrying.
    private var attemptedRendererRecoveryDuringInterruption = false
    private var isAudioSessionInterrupted = false
    private var isCaptureSessionInterrupted = false
    // AVCaptureSession can cause AVKit to request a transient pause while the
    // app reconfigures its camera/audio session. Keep the PiP transport state
    // playing during that explicitly marked window instead of treating the
    // request as a user pause.
    private var captureReconfigurationDepth = 0
    private var keepPlayingAfterCaptureReconfiguration = false
    private var isBackgroundAudioCaptureActive = false
    private var isCameraCaptureActive = false
    private var diagnosticTickCount = 0
    private var lastDiagnosticTickAt: CFTimeInterval = 0
    private var lastRendererSnapshot = ""
    private var lastPlaybackPausedQuery: Bool?
    private var lastTimeRangeDiagnosticAt: CFTimeInterval = 0

    override init() {
        super.init()
        sampleBufferLayer.videoGravity = .resizeAspect
        sampleBufferLayer.backgroundColor = UIColor(red: 0.07, green: 0.085, blue: 0.13, alpha: 1).cgColor
        configureTimebase()
        installSystemInterruptionObservers()

        guard Self.isSupported else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: sampleBufferLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        PiPDiagnostics.shared.log("PiP[\(diagnosticID)] controller configured; requiresLinearPlayback=\(controller.requiresLinearPlayback); autoStart=\(controller.canStartPictureInPictureAutomaticallyFromInline)")
        pipController = controller
    }

    func attach(to view: UIView) {
        PiPDiagnostics.shared.log("PiP host attached; window=\(view.window != nil); bounds=\(Int(view.bounds.width))x\(Int(view.bounds.height))")
        hostView = view
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        if sampleBufferLayer.superlayer !== view.layer {
            sampleBufferLayer.removeFromSuperlayer()
            view.layer.addSublayer(sampleBufferLayer)
        }
        sampleBufferLayer.frame = view.bounds
        sampleBufferLayer.contentsScale = UIScreen.main.scale
    }

    func update(
        script: String,
        characterOffset: Int,
        fontSize: CGFloat,
        textColor: UIColor
    ) {
        renderer.update(
            script: script,
            characterOffset: characterOffset,
            fontSize: fontSize,
            textColor: textColor
        )
    }

    func start() {
        let sampleRenderer = sampleBufferLayer.sampleBufferRenderer
        PiPDiagnostics.shared.log("PiP[\(diagnosticID)] start requested; supported=\(Self.isSupported); status=\(String(describing: sampleRenderer.status)); ready=\(sampleRenderer.isReadyForMoreMediaData); active=\(isPictureInPictureActive); starting=\(isStarting)")
        guard !isShuttingDown, Self.isSupported, pipController != nil,
              let hostView, hostView.window != nil,
              hostView.bounds.width > 0, hostView.bounds.height > 0 else {
            errorMessage = "悬浮提词显示层尚未准备好，请稍候再试。"
            return
        }
        guard !isPictureInPictureActive, !isStarting else { return }

        errorMessage = nil
        isStarting = true
        shouldStartPictureInPictureAfterFirstFrame = true
        pictureInPictureStartRequestedAt = CACurrentMediaTime()
        frameIndex = 0
        sampleBufferLayer.sampleBufferRenderer.flush()
        formatDescription = nil
        // Frame timestamps restart at zero for each PiP session. Recreate the
        // timebase at the same point so the first frames are not treated as
        // already expired after the controller has been alive for a while.
        configureTimebase()
        startDisplayLink()
        renderFrame()
    }

    func setPlaybackState(isPlaying: Bool) {
        guard !isShuttingDown else { return }
        pendingPlaybackPause?.cancel()
        pendingPlaybackPause = nil
        self.isPlaying = isPlaying
        pipController?.invalidatePlaybackState()
    }

    /// Ends this session's PiP ownership and unregisters all system observers.
    /// Keep the AVKit delegate until its asynchronous stop callback arrives.
    func shutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        pendingPlaybackPause?.cancel()
        pendingPlaybackPause = nil
        NotificationCenter.default.removeObserver(self)
        PiPDiagnostics.shared.log("PiP[\(diagnosticID)] shutdown requested")
        if pipController?.isPictureInPictureActive == true || hasPendingAVKitStart {
            // Do not release the AVKit controller/delegate while a start request
            // is still being resolved. AVKit must deliver didStop or failedToStart
            // before this session relinquishes its PiP resources.
            pipController?.stopPictureInPicture()
        } else {
            stop()
            finishShutdown()
        }
    }

    private func finishShutdown() {
        stopDisplayLink()
        pipController?.delegate = nil
        pipController = nil
        hostView = nil
        PiPDiagnostics.shared.log("PiP[\(diagnosticID)] shutdown complete")
    }

    func stop() {
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        } else {
            isStarting = false
            shouldStartPictureInPictureAfterFirstFrame = false
            stopDisplayLink()
        }
    }

    private var isSystemMediaInterrupted: Bool {
        isAudioSessionInterrupted || isCaptureSessionInterrupted
    }

    func beginCaptureReconfiguration(keepPlaying: Bool) {
        guard !isShuttingDown else { return }
        captureReconfigurationDepth += 1
        keepPlayingAfterCaptureReconfiguration = keepPlayingAfterCaptureReconfiguration || keepPlaying
        PiPDiagnostics.shared.log(
            "PiP[\(diagnosticID)] capture reconfiguration began; depth=\(captureReconfigurationDepth); keepPlaying=\(keepPlayingAfterCaptureReconfiguration)"
        )
    }

    func endCaptureReconfiguration() {
        guard captureReconfigurationDepth > 0 else { return }
        captureReconfigurationDepth -= 1
        guard captureReconfigurationDepth == 0 else { return }

        let shouldKeepPlaying = keepPlayingAfterCaptureReconfiguration
        keepPlayingAfterCaptureReconfiguration = false
        guard shouldKeepPlaying, isPictureInPictureActive else { return }

        pendingPlaybackPause?.cancel()
        pendingPlaybackPause = nil
        synchronizeTimebasePlayback(isPlaying: true)
        isPlaying = true
        pipController?.invalidatePlaybackState()
        PiPDiagnostics.shared.log(
            "PiP[\(diagnosticID)] capture reconfiguration ended; playback state restored"
        )
    }

    func setBackgroundAudioCaptureActive(_ active: Bool) {
        guard !isShuttingDown else { return }
        isBackgroundAudioCaptureActive = active
        PiPDiagnostics.shared.log(
            "PiP[\(diagnosticID)] background audio capture active=\(active); appState=\(UIApplication.shared.applicationState.rawValue)"
        )
        guard !active, isPictureInPictureActive, isPlaying else { return }
        synchronizeTimebasePlayback(isPlaying: true)
        isPlaying = true
        pipController?.invalidatePlaybackState()
    }

    func setCameraCaptureActive(_ active: Bool) {
        guard !isShuttingDown else { return }
        isCameraCaptureActive = active
        PiPDiagnostics.shared.log(
            "PiP[\(diagnosticID)] camera capture active=\(active); appState=\(UIApplication.shared.applicationState.rawValue)"
        )
        guard active, isPictureInPictureActive, isPlaying else { return }
        synchronizeTimebasePlayback(isPlaying: true)
        pipController?.invalidatePlaybackState()
    }

    private func installSystemInterruptionObservers() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(audioSessionInterruptionNotification(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
        center.addObserver(
            self,
            selector: #selector(captureSessionWasInterruptedNotification(_:)),
            name: AVCaptureSession.wasInterruptedNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(captureSessionInterruptionEndedNotification(_:)),
            name: AVCaptureSession.interruptionEndedNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationWillResignActiveNotification(_:)),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationDidBecomeActiveNotification(_:)),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc nonisolated private func applicationWillResignActiveNotification(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.logPiPSystemState("application will resign active")
        }
    }

    @objc nonisolated private func applicationDidBecomeActiveNotification(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.logPiPSystemState("application did become active")
        }
    }

    private func audioSessionDiagnosticState() -> String {
        let session = AVAudioSession.sharedInstance()
        let inputs = session.currentRoute.inputs.map { $0.portType.rawValue + ":" + $0.portName }.joined(separator: ",")
        let outputs = session.currentRoute.outputs.map { $0.portType.rawValue + ":" + $0.portName }.joined(separator: ",")
        return "audioCategory=\(session.category.rawValue);audioMode=\(session.mode.rawValue);audioOptions=\(session.categoryOptions.rawValue);otherAudio=\(session.isOtherAudioPlaying);secondarySilenced=\(session.secondaryAudioShouldBeSilencedHint);sampleRate=\(session.sampleRate);inputAvailable=\(session.isInputAvailable);inputs=[\(inputs)];outputs=[\(outputs)]"
    }

    private func logPiPSystemState(_ context: String) {
        let sampleRenderer = sampleBufferLayer.sampleBufferRenderer
        let controller = pipController
        PiPDiagnostics.shared.log(
            "PiP[\(diagnosticID)] system state [\(context)]; active=\(controller?.isPictureInPictureActive ?? false); suspended=\(controller?.isPictureInPictureSuspended ?? false); possible=\(controller?.isPictureInPicturePossible ?? false); requiresLinearPlayback=\(controller?.requiresLinearPlayback ?? false); isPlaying=\(isPlaying); audioInterrupted=\(isAudioSessionInterrupted); captureInterrupted=\(isCaptureSessionInterrupted); starting=\(isStarting); displayLink=\(displayLink != nil); layer=\(String(describing: sampleBufferLayer.status)); renderer=\(String(describing: sampleRenderer.status)); ready=\(sampleRenderer.isReadyForMoreMediaData); flushRequired=\(sampleRenderer.requiresFlushToResumeDecoding); error=\(String(describing: sampleRenderer.error)); frames=\(frameIndex); \(audioSessionDiagnosticState())"
        )
    }

    @objc nonisolated private func audioSessionInterruptionNotification(_ notification: Notification) {
        let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        Task { @MainActor [weak self] in
            self?.handleAudioSessionInterruption(rawType: rawType)
        }
    }

    @objc nonisolated private func captureSessionWasInterruptedNotification(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.setCaptureSessionInterrupted(true)
        }
    }

    @objc nonisolated private func captureSessionInterruptionEndedNotification(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.setCaptureSessionInterrupted(false)
        }
    }

    private func handleAudioSessionInterruption(rawType: UInt?) {
        guard let rawType,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

        switch type {
        case .began:
            isAudioSessionInterrupted = true
            PiPDiagnostics.shared.log("PiP[\(diagnosticID)] recovery paused: audio session interrupted")
        case .ended:
            isAudioSessionInterrupted = false
            PiPDiagnostics.shared.log("PiP audio interruption ended")
            recoverAfterSystemInterruptionIfPossible()
        @unknown default:
            break
        }
    }

    private func setCaptureSessionInterrupted(_ interrupted: Bool) {
        isCaptureSessionInterrupted = interrupted
        PiPDiagnostics.shared.log(
            interrupted
                ? "PiP[\(diagnosticID)] recovery paused: capture session interrupted"
                : "PiP[\(diagnosticID)] capture interruption ended"
        )
        if !interrupted {
            recoverAfterSystemInterruptionIfPossible()
        }
    }

    private func recoverAfterSystemInterruptionIfPossible() {
        guard !isSystemMediaInterrupted else {
            PiPDiagnostics.shared.log("PiP recovery still deferred: another media interruption is active")
            return
        }

        attemptedRendererRecoveryDuringInterruption = false

        // Camera.app can make AVKit report a transient playback pause while
        // it takes the microphone. We deliberately keep the live text stream
        // playing; refresh AVKit's cached playback state after the interruption
        // so its PiP presentation resumes instead of remaining visually paused.
        if isPictureInPictureActive {
            pipController?.invalidatePlaybackState()
            PiPDiagnostics.shared.log("PiP playback state invalidated after system interruption; paused=\(!isPlaying)")
        }

        let sampleRenderer = sampleBufferLayer.sampleBufferRenderer
        if sampleRenderer.status == .failed || sampleRenderer.requiresFlushToResumeDecoding {
            replaceFailedSampleBufferLayerAfterInterruption()
        } else {
            recoverRendererIfNeeded(force: true)
        }
        // If PiP is still active but its display link was stopped during a
        // transient renderer failure, resume frame production after the
        // system has released the camera/audio resources.
        if isPictureInPictureActive, displayLink == nil {
            startDisplayLink()
        }
    }

    private func synchronizeTimebasePlayback(isPlaying: Bool) {
        guard let timebase else {
            PiPDiagnostics.shared.log("PiP[\(diagnosticID)] cannot synchronize playback; timebase=nil")
            return
        }

        // This is a live video stream, not the teleprompter's scroll clock.
        // Keep the sample-buffer timeline advancing even when the prompt is
        // paused; freezing it fills the renderer queue and makes AVKit disable
        // the PiP transport controls while the system Camera is foregrounded.
        let rateStatus = CMTimebaseSetRate(timebase, rate: 1.0)
        PiPDiagnostics.shared.log(
            "PiP[\(diagnosticID)] timebase kept running; promptPlaying=\(isPlaying); rateStatus=\(rateStatus); \(timebaseDiagnosticState())"
        )
    }

    private func timebaseDiagnosticState() -> String {
        guard let timebase else { return "timebase=nil" }
        let currentTime = CMTimebaseGetTime(timebase)
        let rate = CMTimebaseGetRate(timebase)
        return "timebaseTime=\(CMTimeGetSeconds(currentTime));timebaseRate=\(rate)"
    }

    private func configureTimebase() {
        var createdTimebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &createdTimebase
        )
        guard status == noErr, let createdTimebase else { return }
        CMTimebaseSetTime(createdTimebase, time: .zero)
        CMTimebaseSetRate(createdTimebase, rate: 1.0)
        timebase = createdTimebase
        sampleBufferLayer.controlTimebase = createdTimebase
    }

    private func startDisplayLink() {
        stopDisplayLink()
        diagnosticTickCount = 0
        lastDiagnosticTickAt = CACurrentMediaTime()
        PiPDiagnostics.shared.log("DisplayLink started")
        let link = CADisplayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 10,
            maximum: 20,
            preferred: 15
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        if displayLink != nil { PiPDiagnostics.shared.log("DisplayLink stopped; enqueuedFrames=\(frameIndex)") }
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        diagnosticTickCount += 1
        let now = CACurrentMediaTime()
        if now - lastDiagnosticTickAt >= 5 {
            let sampleRenderer = sampleBufferLayer.sampleBufferRenderer
            PiPDiagnostics.shared.log("DisplayLink heartbeat; ticks=\(diagnosticTickCount); enqueuedFrames=\(frameIndex); renderer=\(String(describing: sampleRenderer.status)); ready=\(sampleRenderer.isReadyForMoreMediaData); flushRequired=\(sampleRenderer.requiresFlushToResumeDecoding)")
            logPiPSystemState("display heartbeat")
            diagnosticTickCount = 0
            lastDiagnosticTickAt = now
        }
        renderFrame()
    }

    private func renderFrame() {
        recoverRendererIfNeeded()
        logRendererStateIfChanged()
        guard sampleBufferLayer.sampleBufferRenderer.isReadyForMoreMediaData,
              let pixelBuffer = renderer.makePixelBuffer(
                width: Int(displaySize.width),
                height: Int(displaySize.height)
              ) else { return }

        if formatDescription == nil {
            var description: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &description
            )
            guard status == noErr, let description else { return }
            formatDescription = description
        }

        guard let formatDescription else { return }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: frameRate),
            presentationTimeStamp: CMTime(value: frameIndex, timescale: frameRate),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return }
        sampleBufferLayer.sampleBufferRenderer.enqueue(sampleBuffer)
        frameIndex += 1

        // Keep rendering until AVKit reports that PiP can start. The system
        // may need a short moment to register the sample-buffer source after
        // the first frame has entered the display layer.
        guard shouldStartPictureInPictureAfterFirstFrame else { return }

        let elapsed = CACurrentMediaTime() - (pictureInPictureStartRequestedAt ?? CACurrentMediaTime())
        guard sampleBufferLayer.sampleBufferRenderer.status == .rendering else {
            if elapsed > 3 {
                failPictureInPictureStart(reason: "首帧尚未进入显示状态")
            }
            return
        }

        guard let pipController else {
            failPictureInPictureStart(reason: "系统画中画控制器未创建")
            return
        }

        guard pipController.isPictureInPicturePossible else {
            if elapsed > 3 {
                let bounds = hostView?.bounds ?? .zero
                let attached = hostView?.window != nil
                let layerStatus = String(describing: sampleBufferLayer.status)
                failPictureInPictureStart(
                    reason: "系统暂不允许启动；窗口挂载：\(attached)，显示区域：\(Int(bounds.width))×\(Int(bounds.height))，图层状态：\(layerStatus)"
                )
            }
            return
        }

        shouldStartPictureInPictureAfterFirstFrame = false
        pictureInPictureStartRequestedAt = nil
        hasPendingAVKitStart = true
        PiPDiagnostics.shared.log("PiP[\(diagnosticID)] AVKit start dispatched")
        pipController.startPictureInPicture()
    }

    private func logRendererStateIfChanged() {
        let sampleRenderer = sampleBufferLayer.sampleBufferRenderer
        let snapshot = "status=\(String(describing: sampleRenderer.status));ready=\(sampleRenderer.isReadyForMoreMediaData);flushRequired=\(sampleRenderer.requiresFlushToResumeDecoding);error=\(String(describing: sampleRenderer.error))"
        guard snapshot != lastRendererSnapshot else { return }
        lastRendererSnapshot = snapshot
        PiPDiagnostics.shared.log("Renderer state changed: \(snapshot)")
    }

    /// AVKit may temporarily revoke video-decoder resources when another
    /// system camera app takes control. A failed sample-buffer renderer stays
    /// unable to accept frames until it is flushed back to the unknown state.
    /// A failed AVSampleBufferDisplayLayer can remain blank even after its
    /// renderer reports that a flush succeeded. Build a fresh layer and swap
    /// the active PiP content source once the replacement has a displayable
    /// frame. AVKit supports changing contentSource during an active PiP
    /// session when the replacement source is ready for display.
    private func replaceFailedSampleBufferLayerAfterInterruption() {
        guard isPictureInPictureActive,
              !isReplacingSampleBufferLayer,
              let pipController,
              let hostView else {
            PiPDiagnostics.shared.log("PiP layer replacement skipped; active=\(isPictureInPictureActive); replacing=\(isReplacingSampleBufferLayer); hostAvailable=\(hostView != nil)")
            return
        }

        isReplacingSampleBufferLayer = true
        let previousLayer = sampleBufferLayer
        let replacementLayer = AVSampleBufferDisplayLayer()
        replacementLayer.videoGravity = .resizeAspect
        replacementLayer.backgroundColor = UIColor(red: 0.07, green: 0.085, blue: 0.13, alpha: 1).cgColor
        previousLayer.removeFromSuperlayer()
        hostView.layer.addSublayer(replacementLayer)
        replacementLayer.frame = hostView.bounds
        replacementLayer.contentsScale = UIScreen.main.scale

        sampleBufferLayer = replacementLayer
        formatDescription = nil
        frameIndex = 0
        configureTimebase()
        PiPDiagnostics.shared.log("PiP replacing failed sample-buffer layer; oldStatus=\(String(describing: previousLayer.sampleBufferRenderer.status)); newStatus=\(String(describing: replacementLayer.sampleBufferRenderer.status))")
        renderFrame()

        Task { @MainActor [weak self, weak replacementLayer] in
            let deadline = CACurrentMediaTime() + 4
            while CACurrentMediaTime() < deadline {
                guard let self, let replacementLayer,
                      self.isPictureInPictureActive else {
                    self?.isReplacingSampleBufferLayer = false
                    return
                }

                if replacementLayer.sampleBufferRenderer.status == .rendering, self.frameIndex > 0 {
                    let source = AVPictureInPictureController.ContentSource(
                        sampleBufferDisplayLayer: replacementLayer,
                        playbackDelegate: self
                    )
                    pipController.contentSource = source
                    pipController.invalidatePlaybackState()
                    self.isReplacingSampleBufferLayer = false
                    PiPDiagnostics.shared.log("PiP active content source replaced with fresh sample-buffer layer; readyForDisplay=true; renderer=\(String(describing: replacementLayer.sampleBufferRenderer.status))")
                    return
                }

                self.renderFrame()
                try? await Task.sleep(for: .milliseconds(50))
            }

            self?.isReplacingSampleBufferLayer = false
            PiPDiagnostics.shared.log("PiP layer replacement timed out; newReady=\(replacementLayer.map { $0.sampleBufferRenderer.status == .rendering } ?? false); renderer=\(String(describing: replacementLayer?.sampleBufferRenderer.status))")
        }
    }

    private func recoverRendererIfNeeded(force: Bool = false) {
        let interrupted = isSystemMediaInterrupted
        if interrupted {
            // Don't repeatedly flush a renderer while iOS is still handling
            // the competing camera/audio session. Replace a failed layer only
            // after all interruption notifications have ended.
            return
        }

        let sampleRenderer = sampleBufferLayer.sampleBufferRenderer
        guard sampleRenderer.status == .failed || sampleRenderer.requiresFlushToResumeDecoding else {
            return
        }

        // Avoid repeatedly flushing while iOS still owns the rendering resources.
        let now = CACurrentMediaTime()
        guard force || now - lastRendererRecoveryAt >= 1.0 else { return }
        lastRendererRecoveryAt = now

        let context = interrupted ? "during system interruption" : "after system interruption"
        PiPDiagnostics.shared.log("Renderer recovery flush begin (\(context)); pipActive=\(isPictureInPictureActive); appState=\(UIApplication.shared.applicationState.rawValue); status=\(String(describing: sampleRenderer.status)); ready=\(sampleRenderer.isReadyForMoreMediaData); flushRequired=\(sampleRenderer.requiresFlushToResumeDecoding); error=\(String(describing: sampleRenderer.error))")

        sampleRenderer.flush()
        formatDescription = nil
        frameIndex = 0
        configureTimebase()
        PiPDiagnostics.shared.log("Renderer recovery flush end (\(context)); status=\(String(describing: sampleRenderer.status)); ready=\(sampleRenderer.isReadyForMoreMediaData); flushRequired=\(sampleRenderer.requiresFlushToResumeDecoding)")
    }

    private func failPictureInPictureStart(reason: String) {
        shouldStartPictureInPictureAfterFirstFrame = false
        pictureInPictureStartRequestedAt = nil
        isStarting = false
        PiPDiagnostics.shared.log("PiP start failed: \(reason)")
        errorMessage = "悬浮提词启动失败：\(reason)"
        stopDisplayLink()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        if playing {
            pendingPlaybackPause?.cancel()
            pendingPlaybackPause = nil
            synchronizeTimebasePlayback(isPlaying: true)
            isPlaying = true
            // Keep AVKit's cached transport state synchronized with the
            // delegate state after accepting its request to resume playback.
            pictureInPictureController.invalidatePlaybackState()
            PiPDiagnostics.shared.log("PiP[\(diagnosticID)] playback delegate setPlaying=true; playback state invalidated; active=\(pictureInPictureController.isPictureInPictureActive); suspended=\(pictureInPictureController.isPictureInPictureSuspended); possible=\(pictureInPictureController.isPictureInPicturePossible); requiresLinearPlayback=\(pictureInPictureController.requiresLinearPlayback); renderer=\(String(describing: sampleBufferLayer.sampleBufferRenderer.status))")
            onPlaybackChanged?(true)
            return
        }

        if (captureReconfigurationDepth > 0 && keepPlayingAfterCaptureReconfiguration)
            || ((isBackgroundAudioCaptureActive || isCameraCaptureActive)
                && UIApplication.shared.applicationState != .active) {
            pendingPlaybackPause?.cancel()
            pendingPlaybackPause = nil
            synchronizeTimebasePlayback(isPlaying: true)
            isPlaying = true
            pictureInPictureController.invalidatePlaybackState()
            PiPDiagnostics.shared.log(
                "PiP[\(diagnosticID)] ignored transient pause during capture/audio handoff; playback state invalidated"
            )
            return
        }

        // iOS can report a transient PiP pause while another app (notably
        // Camera) interrupts this app's audio/capture session. Give the
        // interruption notifications time to arrive before treating it as
        // an intentional user pause.
        pendingPlaybackPause?.cancel()
        PiPDiagnostics.shared.log("PiP[\(diagnosticID)] playback delegate setPlaying=false; awaiting interruption check; active=\(pictureInPictureController.isPictureInPictureActive); suspended=\(pictureInPictureController.isPictureInPictureSuspended); possible=\(pictureInPictureController.isPictureInPicturePossible); requiresLinearPlayback=\(pictureInPictureController.requiresLinearPlayback); audioInterrupted=\(isAudioSessionInterrupted); captureInterrupted=\(isCaptureSessionInterrupted); renderer=\(String(describing: sampleBufferLayer.sampleBufferRenderer.status))")
        pendingPlaybackPause = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, !Task.isCancelled else { return }
            self.pendingPlaybackPause = nil
            guard !self.isSystemMediaInterrupted else {
                PiPDiagnostics.shared.log("PiP[\(self.diagnosticID)] ignored transient pause during system interruption")
                return
            }
            self.synchronizeTimebasePlayback(isPlaying: false)
            self.isPlaying = false
            // AVKit asks this delegate for the updated paused state when the
            // cached playback state is invalidated.
            self.pipController?.invalidatePlaybackState()
            PiPDiagnostics.shared.log("PiP[\(self.diagnosticID)] playback pause confirmed; playback state invalidated")
            self.onPlaybackChanged?(false)
        }
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        // This is a live sample-buffer stream, not a finite video asset.
        let range = CMTimeRange(start: .zero, duration: .positiveInfinity)
        let now = CACurrentMediaTime()
        if now - lastTimeRangeDiagnosticAt >= 2 {
            lastTimeRangeDiagnosticAt = now
            PiPDiagnostics.shared.log(
                "PiP[\(diagnosticID)] AVKit queried playable time range; valid=\(CMTIMERANGE_IS_VALID(range)); start=\(CMTimeGetSeconds(range.start)); duration=\(CMTimeGetSeconds(range.duration)); \(timebaseDiagnosticState()); \(audioSessionDiagnosticState())"
            )
        }
        return range
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        let paused = !isPlaying
        if lastPlaybackPausedQuery != paused {
            lastPlaybackPausedQuery = paused
            PiPDiagnostics.shared.log(
                "PiP[\(diagnosticID)] AVKit queried playback paused; returned=\(paused); isPlaying=\(isPlaying); active=\(pictureInPictureController.isPictureInPictureActive); suspended=\(pictureInPictureController.isPictureInPictureSuspended); \(timebaseDiagnosticState())"
            )
        }
        return paused
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        let seconds = CMTimeGetSeconds(skipInterval)
        PiPDiagnostics.shared.log(
            "PiP[\(diagnosticID)] AVKit skip request; interval=\(seconds); isPlaying=\(isPlaying); \(timebaseDiagnosticState())"
        )
        onSkipInterval?(seconds)
        PiPDiagnostics.shared.log(
            "PiP[\(diagnosticID)] AVKit skip handler returned; interval=\(seconds); \(timebaseDiagnosticState())"
        )
        completionHandler()
        PiPDiagnostics.shared.log(
            "PiP[\(diagnosticID)] AVKit skip completion called; interval=\(seconds)"
        )
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        // The PiP system may resize its window independently of the source layer.
        // The source keeps a stable 16:9 frame and lets AVKit scale it.
    }

    func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        isStarting = false
        hasPendingAVKitStart = false
        shouldStartPictureInPictureAfterFirstFrame = false
        isPictureInPictureActive = true
        PiPDiagnostics.shared.log("PiP didStart; renderer=\(String(describing: sampleBufferLayer.sampleBufferRenderer.status)); frames=\(frameIndex)")
        if isShuttingDown {
            PiPDiagnostics.shared.log("PiP[\(diagnosticID)] start completed during shutdown; stopping immediately")
            pictureInPictureController.stopPictureInPicture()
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        isStarting = false
        hasPendingAVKitStart = false
        shouldStartPictureInPictureAfterFirstFrame = false
        isPictureInPictureActive = false
        PiPDiagnostics.shared.log("PiP[\(diagnosticID)] didStop; renderer=\(String(describing: sampleBufferLayer.sampleBufferRenderer.status)); frames=\(frameIndex)")
        stopDisplayLink()
        if isShuttingDown { finishShutdown() }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        isStarting = false
        hasPendingAVKitStart = false
        shouldStartPictureInPictureAfterFirstFrame = false
        pictureInPictureStartRequestedAt = nil
        isPictureInPictureActive = false
        errorMessage = error.localizedDescription
        PiPDiagnostics.shared.log("PiP[\(diagnosticID)] failedToStart: \(error.localizedDescription)")
        stopDisplayLink()
        if isShuttingDown { finishShutdown() }
    }
}

@MainActor
private final class PiPTeleprompterRenderer {
    private var script = ""
    private var characterOffset = 0
    private var fontSize: CGFloat = 34
    private var textColor: UIColor = .white
    private var measuredTextHeight: CGFloat = 0
    private var cachedWidth: Int = 0
    private var pixelBufferPool: CVPixelBufferPool?
    private var pixelBufferPoolSize = CGSize.zero

    func update(
        script: String,
        characterOffset: Int,
        fontSize: CGFloat,
        textColor: UIColor
    ) {
        let layoutChanged = self.script != script
            || self.fontSize != fontSize
            || self.textColor != textColor
        self.script = script
        self.characterOffset = max(0, min(characterOffset, script.count))
        self.fontSize = fontSize
        self.textColor = textColor
        if layoutChanged { cachedWidth = 0 }
    }

    func makePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pixelBufferPool == nil
            || pixelBufferPoolSize.width != CGFloat(width)
            || pixelBufferPoolSize.height != CGFloat(height) {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
                // AVSampleBufferDisplayLayer shares pixel data through IOSurface.
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            var pool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                nil,
                attributes as CFDictionary,
                &pool
            ) == kCVReturnSuccess, let pool else { return nil }
            pixelBufferPool = pool
            pixelBufferPoolSize = CGSize(width: width, height: height)
        }

        guard let pool = pixelBufferPool else { return nil }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault,
            pool,
            &pixelBuffer
        ) == kCVReturnSuccess, let pixelBuffer else { return nil }

        draw(into: pixelBuffer, width: width, height: height)
        return pixelBuffer
    }

    private func draw(into buffer: CVPixelBuffer, width: Int, height: Int) {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return }

        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        // Keep the PiP prompt readable beneath AVKit's temporary control
        // overlay dimming, especially while the camera owns the foreground.
        context.setFillColor(UIColor(red: 0.07, green: 0.085, blue: 0.13, alpha: 1).cgColor)
        context.fill(canvas)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = fontSize * 0.28
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: textColor,
            .paragraphStyle: paragraph
        ]
        let visibleText = script.isEmpty ? "Textream" : script
        let attributed = NSMutableAttributedString(string: visibleText, attributes: attributes)
        let widthForText = CGFloat(width) - 64

        if cachedWidth != width || measuredTextHeight == 0 {
            measuredTextHeight = attributed.boundingRect(
                with: CGSize(width: widthForText, height: 1_000_000),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            ).height
            cachedWidth = width
        }

        if characterOffset > 0, !script.isEmpty {
            let readLength = min(characterOffset, attributed.length)
            if readLength > 0 {
                attributed.addAttribute(
                    .foregroundColor,
                    value: textColor.withAlphaComponent(0.58),
                    range: NSRange(location: 0, length: readLength)
                )
            }
        }

        let progress = script.isEmpty ? 0 : CGFloat(characterOffset) / CGFloat(max(1, script.count))
        let maxOffset = max(0, measuredTextHeight - CGFloat(height) * 0.72)
        let scrollOffset = maxOffset * min(1, max(0, progress))
        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        attributed.draw(
            with: CGRect(
                x: 32,
                y: CGFloat(height) * 0.16 - scrollOffset,
                width: widthForText,
                height: max(measuredTextHeight + CGFloat(height), CGFloat(height) * 2)
            ),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        UIGraphicsPopContext()
        context.flush()
        context.restoreGState()
    }
}

private final class PiPSampleBufferHostView: UIView {
    var onLayout: ((UIView) -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?(self)
    }
}

struct PiPSampleBufferHost: UIViewRepresentable {
    let controller: PiPTeleprompterController

    func makeUIView(context: Context) -> UIView {
        let view = PiPSampleBufferHostView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onLayout = { [weak controller] host in
            controller?.attach(to: host)
        }
        controller.attach(to: view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        controller.attach(to: view)
    }
}
