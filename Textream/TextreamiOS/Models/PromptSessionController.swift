import Combine
import CoreGraphics
import Foundation
import Observation

enum PromptScrollSpeedAdjustment {
    static let minimumSpeed = 0.5
    static let maximumSpeed = 8.0
    static let speedStep = 0.5

    static func isHorizontalSwipe(
        velocity: CGPoint,
        translation: CGPoint = .zero
    ) -> Bool {
        // Very slow drags can cross UIPanGestureRecognizer's movement
        // threshold while reporting almost no instantaneous velocity. Use
        // their accumulated translation only in that low-velocity case.
        let vector = max(abs(velocity.x), abs(velocity.y)) >= 24
            ? velocity
            : translation
        let horizontal = abs(vector.x)
        let vertical = abs(vector.y)
        return horizontal > vertical * 1.35
    }

    static func adjustedSpeed(
        startingSpeed: Double,
        horizontalTranslation: CGFloat,
        viewWidth: CGFloat
    ) -> Double {
        let effectiveWidth = max(160, Double(viewWidth))
        // A full-width swipe changes four words per second. The same gesture
        // therefore has a consistent feel in portrait and landscape.
        let delta = Double(horizontalTranslation) / effectiveWidth * 4
        let unsnapped = startingSpeed + delta
        let snapped = (unsnapped / speedStep).rounded() * speedStep
        return min(maximumSpeed, max(minimumSpeed, snapped))
    }
}

/// A reference-type owner for SwiftUI's StateObject storage.
///
/// PromptSessionView is frequently reconstructed as its parent updates. Keeping
/// the session controller behind StateObject prevents those view value
/// reconstructions from creating extra PiP/capture controllers and observers.
@MainActor
final class PromptSessionControllerStore: ObservableObject {
    @Published private(set) var controller: PromptSessionController

    init(configuration: PromptSessionConfiguration) {
        controller = PromptSessionController(configuration: configuration)
    }
}

@Observable
@MainActor
final class PromptSessionController {
    let configuration: PromptSessionConfiguration
    let prompt: PromptScript
    let speechFollower: SpeechFollower
    let captureController: CaptureController
    let pipController: PiPTeleprompterController

    private(set) var isPrepared = false
    private(set) var isPromptRunning = false
    private(set) var showsCamera: Bool
    private(set) var timerWordProgress: Double = 0
    private(set) var preparationMessage = TextreamStrings.string("Preparing…", comment: "")
    private(set) var isUserScrolling = false
    private(set) var isSpeechReady = false
    private(set) var scrollSpeed: Double
    private(set) var isAdjustingScrollSpeed = false

    @ObservationIgnored private var progressTimer: Timer?
    @ObservationIgnored private var lastTickTime: TimeInterval?
    @ObservationIgnored private var wasRunningBeforeManualScroll = false
    @ObservationIgnored private var scrollSpeedAtGestureStart: Double
    @ObservationIgnored private var restoreCaptureAfterBackground = false
    @ObservationIgnored private var backgroundSpeechInputReady = false
    @ObservationIgnored private var usesBackgroundScrollFallback = false

    init(configuration: PromptSessionConfiguration) {
        self.configuration = configuration
        prompt = PromptScript(configuration.script)
        showsCamera = configuration.usesCamera
        let initialScrollSpeed = min(
            PromptScrollSpeedAdjustment.maximumSpeed,
            max(PromptScrollSpeedAdjustment.minimumSpeed, configuration.scrollSpeed)
        )
        scrollSpeed = initialScrollSpeed
        scrollSpeedAtGestureStart = initialScrollSpeed
        speechFollower = SpeechFollower()
        captureController = CaptureController()
        pipController = PiPTeleprompterController()
        captureController.connectSpeechFollower(speechFollower)
        pipController.onPlaybackChanged = { [weak self] isPlaying in
            self?.setPromptRunning(isPlaying)
        }
        pipController.onSkipInterval = { [weak self] interval in
            self?.skipPrompt(by: interval)
        }
    }

    var effectiveCharacterCount: Int {
        if usesBackgroundScrollFallback {
            return prompt.characterOffset(forWordProgress: timerWordProgress)
        }
        return switch configuration.followMode {
        case .wordTracking:
            speechFollower.recognizedCharacterCount
        case .classic, .voiceActivated:
            prompt.characterOffset(forWordProgress: timerWordProgress)
        }
    }

    /// The fractional word position used by the two timer-driven modes.
    /// Keeping this value fractional is important: a character offset only
    /// changes in integer steps and cannot drive a genuinely smooth scroll.
    var continuousWordProgress: Double? {
        if usesBackgroundScrollFallback {
            return timerWordProgress
        }
        return switch configuration.followMode {
        case .classic, .voiceActivated:
            timerWordProgress
        case .wordTracking:
            nil
        }
    }

    var progress: Double {
        guard prompt.characterCount > 0 else { return 0 }
        return min(1, Double(effectiveCharacterCount) / Double(prompt.characterCount))
    }

    var isFinished: Bool {
        prompt.characterCount > 0 && effectiveCharacterCount >= prompt.characterCount
    }

    var canRecord: Bool {
        isPrepared
            && captureController.recordingState == .idle
            && captureController.isCameraAvailable
            && captureController.isAudioAvailable
            && captureController.isPhotosAccessReady
            && !captureController.isSwitchingCamera
            && !captureController.canRetrySave
            && canStartPrompt
    }

    var canStartPrompt: Bool {
        isPrepared
            && (configuration.followMode != .wordTracking || isSpeechReady)
            && (
                !configuration.requiresAudioCapture
                    || captureController.isAudioAvailable
                    || (configuration.followMode == .wordTracking && backgroundSpeechInputReady)
            )
    }

    var canAdjustScrollSpeed: Bool {
        configuration.followMode == .classic || configuration.followMode == .voiceActivated
    }

    var errorMessage: String? {
        pipController.errorMessage ?? captureController.errorMessage ?? speechFollower.errorMessage
    }

    var statusText: String {
        if captureController.isSaving { return TextreamStrings.string("Saving to Photos…", comment: "") }
        if captureController.recordingState == .starting { return TextreamStrings.string("Preparing recording…", comment: "") }
        if captureController.recordingState == .stopping { return TextreamStrings.string("Finishing recording…", comment: "") }
        if captureController.isActivelyRecording {
            return Self.durationString(captureController.elapsedRecordingTime)
        }
        if !isPrepared { return preparationMessage }
        if isFinished { return TextreamStrings.string("Script complete", comment: "") }
        if !isPromptRunning {
            if configuration.sessionMode == .record {
                return captureController.canRetrySave
                    ? TextreamStrings.string("Recording pending", comment: "")
                    : (canRecord ? TextreamStrings.string("Ready to record", comment: "") : TextreamStrings.string("Recording unavailable", comment: ""))
            }
            return TextreamStrings.string("Paused", comment: "")
        }
        switch configuration.followMode {
        case .classic:
            return TextreamStrings.string("Auto-scrolling", comment: "")
        case .voiceActivated:
            return speechFollower.isSpeaking ? TextreamStrings.string("Following your voice", comment: "") : TextreamStrings.string("Waiting for your voice", comment: "")
        case .wordTracking:
            return speechFollower.isStarting ? TextreamStrings.string("Starting speech recognition…", comment: "") : TextreamStrings.string("Following your words", comment: "")
        }
    }

    func prepare() async {
        guard !isPrepared else { return }
        preparationMessage = TextreamStrings.string("Preparing speech…", comment: "")
        let speechReady = await speechFollower.prepare(
            source: prompt,
            mode: configuration.followMode,
            localeIdentifier: configuration.speechLocaleIdentifier
        )

        preparationMessage = showsCamera ? TextreamStrings.string("Preparing camera…", comment: "") : TextreamStrings.string("Preparing microphone…", comment: "")
        let captureReady = await captureController.prepare(
            cameraEnabled: showsCamera,
            audioEnabled: configuration.requiresAudioCapture,
            audioAnalysisEnabled: configuration.audioAnalysisEnabled,
            cameraRequired: configuration.sessionMode == .record
        )
        if configuration.sessionMode == .record, captureReady {
            preparationMessage = TextreamStrings.string("Preparing Photos…", comment: "")
            _ = await captureController.preparePhotosAccessForRecording()
        }
        guard !Task.isCancelled else { return }
        isSpeechReady = speechReady
        isPrepared = true
        startProgressTimer()

        guard configuration.sessionMode == .read else {
            isPromptRunning = false
            return
        }

        if canStartPrompt {
            startPrompt()
        } else {
            isPromptRunning = false
        }
    }

    func toggleReadPause() {
        isPromptRunning ? pausePrompt() : startPrompt()
    }

    func togglePictureInPicture() {
        guard configuration.sessionMode == .read else { return }
        if pipController.isPictureInPictureActive || pipController.isStarting {
            pipController.stop()
            return
        }
        pipController.update(
            script: prompt.text,
            characterOffset: effectiveCharacterCount,
            fontSize: configuration.fontSize.pointSize,
            textColor: configuration.textColor.uiColor
        )
        pipController.setPlaybackState(isPlaying: isPromptRunning)
        pipController.start()
    }

    func setPromptRunning(_ shouldRun: Bool) {
        guard shouldRun != isPromptRunning else { return }
        if shouldRun {
            startPrompt()
        } else {
            pausePrompt()
        }
    }

    func skipPrompt(by interval: TimeInterval) {
        switch configuration.followMode {
        case .wordTracking:
            if usesBackgroundScrollFallback {
                let target = min(
                    Double(prompt.words.count),
                    max(0, timerWordProgress + interval * scrollSpeed)
                )
                timerWordProgress = target
                updatePictureInPictureProgress()
                return
            }
            let scalars = prompt.text.unicodeScalars
            let hanCount = scalars.filter {
                (0x3400...0x4DBF).contains($0.value)
                    || (0x4E00...0x9FFF).contains($0.value)
                    || (0xF900...0xFAFF).contains($0.value)
                    || (0x20000...0x2FA1F).contains($0.value)
            }.count
            let isChineseScript = !scalars.isEmpty
                && Double(hanCount) / Double(scalars.count) > 0.15
            let charactersPerSecond = isChineseScript ? 5.0 : 14.0
            let target = speechFollower.recognizedCharacterCount
                + Int((interval * charactersPerSecond).rounded())
            jump(to: target)

        case .classic, .voiceActivated:
            let target = min(
                Double(prompt.words.count),
                max(0, timerWordProgress + interval * scrollSpeed)
            )
            jump(to: prompt.characterOffset(forWordProgress: target))
        }
    }

    func updatePictureInPictureProgress() {
        pipController.update(
            script: prompt.text,
            characterOffset: effectiveCharacterCount,
            fontSize: configuration.fontSize.pointSize,
            textColor: configuration.textColor.uiColor
        )
    }

    func toggleRecording() async {
        guard configuration.sessionMode == .record else { return }
        if captureController.isRecording {
            captureController.stopRecording()
            pausePrompt()
        } else {
            guard canRecord else { return }
            let started = await captureController.startRecording()
            if started { startPrompt() }
        }
    }

    func retrySaving() async {
        await captureController.retrySaving()
    }

    func discardPendingRecording() {
        captureController.discardPendingRecording()
    }

    func switchCamera() {
        captureController.switchCamera()
    }

    func toggleCameraVisibility() async {
        guard configuration.sessionMode == .read, !captureController.isRecording else { return }
        let nextShowsCamera = !showsCamera
        let keepPiPPlaying = pipController.isPictureInPictureActive && isPromptRunning
        pipController.beginCaptureReconfiguration(keepPlaying: keepPiPPlaying)
        defer { pipController.endCaptureReconfiguration() }
        pipController.setCameraCaptureActive(nextShowsCamera)
        showsCamera = nextShowsCamera
        let prepared = await captureController.prepare(
            cameraEnabled: nextShowsCamera,
            audioEnabled: configuration.requiresAudioCapture,
            audioAnalysisEnabled: configuration.audioAnalysisEnabled
        )
        if !prepared, nextShowsCamera {
            showsCamera = false
            pipController.setCameraCaptureActive(false)
        }
    }

    func beginManualScroll() {
        guard !isUserScrolling else { return }
        wasRunningBeforeManualScroll = isPromptRunning
        isUserScrolling = true
    }

    func finishManualScroll(at characterOffset: Int) {
        let clamped = max(0, min(characterOffset, prompt.characterCount))
        switch configuration.followMode {
        case .wordTracking:
            if usesBackgroundScrollFallback {
                timerWordProgress = prompt.wordProgress(forCharacterOffset: clamped)
            } else {
                speechFollower.jump(to: clamped)
            }
        case .classic, .voiceActivated:
            timerWordProgress = prompt.wordProgress(forCharacterOffset: clamped)
        }
        isUserScrolling = false
        if wasRunningBeforeManualScroll { lastTickTime = ProcessInfo.processInfo.systemUptime }
    }

    func jump(to characterOffset: Int) {
        finishManualScroll(at: characterOffset)
        updatePictureInPictureProgress()
    }

    func beginScrollSpeedAdjustment() {
        guard canAdjustScrollSpeed else { return }
        scrollSpeedAtGestureStart = scrollSpeed
        isAdjustingScrollSpeed = true
    }

    func updateScrollSpeedAdjustment(horizontalTranslation: CGFloat, viewWidth: CGFloat) {
        guard isAdjustingScrollSpeed, canAdjustScrollSpeed else { return }
        scrollSpeed = PromptScrollSpeedAdjustment.adjustedSpeed(
            startingSpeed: scrollSpeedAtGestureStart,
            horizontalTranslation: horizontalTranslation,
            viewWidth: viewWidth
        )
    }

    func setScrollSpeed(_ speed: Double) {
        scrollSpeed = min(
            PromptScrollSpeedAdjustment.maximumSpeed,
            max(PromptScrollSpeedAdjustment.minimumSpeed, speed)
        )
        scrollSpeedAtGestureStart = scrollSpeed
    }

    func finishScrollSpeedAdjustment() {
        isAdjustingScrollSpeed = false
    }

    func handleSceneBecameInactive(keepRunningInPictureInPicture: Bool) async {
        if captureController.isRecording { captureController.stopRecording() }
        finishScrollSpeedAdjustment()

        guard keepRunningInPictureInPicture else {
            pausePrompt()
            return
        }

        // Word tracking needs microphone input even when Textream's own camera
        // preview is disabled. Release the app's AVCaptureSession before trying
        // the independent audio-engine path while the system Camera is foregrounded.
        if configuration.followMode == .wordTracking, isPromptRunning {
            let keepPiPPlaying = pipController.isPictureInPictureActive || pipController.isStarting
            restoreCaptureAfterBackground = true
            PiPDiagnostics.shared.log("Background speech handoff requested; ownCameraPreview=\(showsCamera); captureRunning=\(captureController.isSessionRunning)")
            _ = await captureController.prepare(
                cameraEnabled: false,
                audioEnabled: false,
                audioAnalysisEnabled: false
            )
            if keepPiPPlaying {
                // The foreground Camera app owns the camera and microphone.
                // Do not start a second AVAudioEngine here: changing the audio
                // session to Measurement makes AVKit dim and restrict PiP.
                timerWordProgress = prompt.wordProgress(
                    forCharacterOffset: speechFollower.recognizedCharacterCount
                )
                usesBackgroundScrollFallback = true
                speechFollower.pause()
                backgroundSpeechInputReady = false
                pipController.setBackgroundAudioCaptureActive(false)
                PiPDiagnostics.shared.log(
                    "PiP external-camera mode; background speech disabled; timer fallback active"
                )
            } else {
                let started = speechFollower.startBackgroundAudioEngineCapture()
                backgroundSpeechInputReady = started
            }
            PiPDiagnostics.shared.log("Background speech audio experiment; engineStarted=\(backgroundSpeechInputReady); promptRunning=\(isPromptRunning); canStartPrompt=\(canStartPrompt)")
        }
    }

    func handleSceneBecameActive() async {
        speechFollower.stopBackgroundAudioEngineCapture()
        pipController.setBackgroundAudioCaptureActive(false)
        backgroundSpeechInputReady = false
        let wasUsingBackgroundScrollFallback = usesBackgroundScrollFallback
        usesBackgroundScrollFallback = false
        guard restoreCaptureAfterBackground,
              !pipController.isPictureInPictureActive else { return }
        restoreCaptureAfterBackground = false
        _ = await captureController.prepare(
            cameraEnabled: showsCamera,
            audioEnabled: configuration.requiresAudioCapture,
            audioAnalysisEnabled: configuration.audioAnalysisEnabled
        )
        if wasUsingBackgroundScrollFallback, isPromptRunning {
            speechFollower.resume()
        }
    }

    func finish() async {
        if captureController.isRecording { captureController.stopRecording() }
        let deadline = Date().addingTimeInterval(12)
        while (captureController.isRecording || captureController.isSaving), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        shutdown()
    }

    func shutdown() {
        pipController.shutdown()
        progressTimer?.invalidate()
        progressTimer = nil
        speechFollower.stop()
        captureController.shutdown()
        isAdjustingScrollSpeed = false
        isPromptRunning = false
    }

    private func startPrompt() {
        guard canStartPrompt, !isFinished else { return }
        isPromptRunning = true
        pipController.setPlaybackState(isPlaying: true)
        lastTickTime = ProcessInfo.processInfo.systemUptime
        switch configuration.followMode {
        case .classic:
            break
        case .wordTracking, .voiceActivated:
            if usesBackgroundScrollFallback {
                break
            } else if speechFollower.isListening {
                speechFollower.resume()
            } else {
                speechFollower.start()
            }
        }
    }

    private func pausePrompt() {
        isPromptRunning = false
        pipController.setPlaybackState(isPlaying: false)
        lastTickTime = nil
        if configuration.followMode != .classic { speechFollower.pause() }
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        lastTickTime = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        progressTimer = timer
        // A scheduled timer uses the default run-loop mode and pauses while
        // UIKit is tracking touches. The prompter must continue advancing while
        // controls are held or the user is interacting with the camera UI.
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastTickTime = now }
        guard isPromptRunning, !isUserScrolling, !isFinished else { return }
        let elapsed = min(0.25, max(0, now - (lastTickTime ?? now)))
        switch configuration.followMode {
        case .classic:
            timerWordProgress = min(
                Double(prompt.words.count),
                timerWordProgress + scrollSpeed * elapsed
            )
        case .voiceActivated:
            if speechFollower.isListening && speechFollower.isSpeaking {
                timerWordProgress = min(
                    Double(prompt.words.count),
                    timerWordProgress + scrollSpeed * elapsed
                )
            }
        case .wordTracking:
            if usesBackgroundScrollFallback {
                timerWordProgress = min(
                    Double(prompt.words.count),
                    timerWordProgress + scrollSpeed * elapsed
                )
            }
        }
        updatePictureInPictureProgress()
    }

    static func durationString(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration.rounded(.down)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
