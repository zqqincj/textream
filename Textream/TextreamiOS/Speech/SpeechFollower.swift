@preconcurrency import AVFoundation
import Foundation
import Observation
import Speech

@Observable
@MainActor
final class SpeechFollower {
    private(set) var recognizedCharacterCount = 0
    private(set) var isListening = false
    private(set) var isStarting = false
    private(set) var isSpeaking = false
    private(set) var audioLevels: [CGFloat] = Array(repeating: 0, count: 30)
    private(set) var lastSpokenText = ""
    private(set) var errorMessage: String?

    @ObservationIgnored private var source = PromptScript("")
    @ObservationIgnored private var matcher = PromptMatcher(source: PromptScript(""))
    @ObservationIgnored private var mode: FollowMode = .classic
    @ObservationIgnored private var localeIdentifier = "en-US"
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var voiceActivityDetector = VoiceActivityDetector()
    @ObservationIgnored private var restartTimer: Timer?
    @ObservationIgnored private var pendingRestart: DispatchWorkItem?
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var shouldFollow = false
    @ObservationIgnored private var spokenAnchorPrefix = ""
    @ObservationIgnored private var lastJumpAt = Date.distantPast
    @ObservationIgnored private let backgroundAudioEngine = AVAudioEngine()
    @ObservationIgnored private var isBackgroundAudioEngineRunning = false
    @ObservationIgnored nonisolated(unsafe) private var backgroundAudioBufferCount = 0

    @ObservationIgnored nonisolated private let requestLock = NSLock()
    @ObservationIgnored nonisolated(unsafe) private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?

    func prepare(source: PromptScript, mode: FollowMode, localeIdentifier: String) async -> Bool {
        stop(resetProgress: true)
        self.source = source
        self.matcher = PromptMatcher(source: source)
        self.mode = mode
        self.localeIdentifier = Self.resolvedLocaleIdentifier(for: source.text, preferred: localeIdentifier)
        recognizedCharacterCount = matcher.recognizedCharacterCount
        errorMessage = nil

        guard mode == .wordTracking else { return true }
        let authorization = await Self.requestAuthorization()
        guard authorization == .authorized else {
            errorMessage = TextreamStrings.string("Speech Recognition access is required for Word Tracking.", comment: "")
            return false
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)) else {
            errorMessage = TextreamStrings.string("Speech recognition is not supported for the selected language.", comment: "")
            return false
        }
        self.recognizer = recognizer
        return true
    }

    func start() {
        guard !source.text.isEmpty else { return }
        shouldFollow = true
        errorMessage = nil
        voiceActivityDetector.reset()
        isSpeaking = false
        retryCount = 0

        switch mode {
        case .classic:
            isStarting = false
            isListening = false
        case .voiceActivated:
            isStarting = false
            isListening = true
        case .wordTracking:
            beginRecognition()
        }
    }

    func pause() {
        shouldFollow = false
        isListening = false
        isStarting = false
        isSpeaking = false
        voiceActivityDetector.reset()
        cleanupRecognition()
    }

    func resume() {
        guard !source.text.isEmpty else { return }
        matcher.restartFromCurrentProgress()
        start()
    }

    /// Restart recognition after iOS releases the microphone/capture session.
    /// Keep the current follow intent and matched script position unchanged.
    func captureInterruptionEnded() {
        guard shouldFollow, mode == .wordTracking else { return }
        pendingRestart?.cancel()
        pendingRestart = nil
        retryCount = 0
        beginRecognition()
    }

    func stop(resetProgress: Bool = false) {
        stopBackgroundAudioEngineCapture()
        pause()
        if resetProgress {
            matcher.reset(source: source)
            recognizedCharacterCount = matcher.recognizedCharacterCount
            lastSpokenText = ""
            audioLevels = Array(repeating: 0, count: 30)
        }
    }

    func jump(to characterOffset: Int) {
        let previous = recognizedCharacterCount
        recognizedCharacterCount = matcher.jump(to: characterOffset)
        let distance = abs(recognizedCharacterCount - previous)
        if mode == .wordTracking, shouldFollow {
            if distance > 500 {
                beginRecognition()
            } else {
                spokenAnchorPrefix = lastSpokenText
                lastJumpAt = Date()
            }
        }
    }

    func processAudioLevel(_ level: CGFloat, at timestamp: TimeInterval? = nil) {
        let now = timestamp ?? ProcessInfo.processInfo.systemUptime
        var nextLevels = audioLevels
        nextLevels.append(level)
        if nextLevels.count > 30 {
            nextLevels.removeFirst(nextLevels.count - 30)
        }
        // Publish one snapshot per coalesced sample. Mutating the observed
        // array twice caused two SwiftUI invalidations for every meter tick.
        audioLevels = nextLevels
        voiceActivityDetector.process(level: level, at: now)
        let speaking = voiceActivityDetector.isActive(at: now)
        if isSpeaking != speaking { isSpeaking = speaking }
    }

    nonisolated func consumeAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        requestLock.lock()
        recognitionRequest?.appendAudioSampleBuffer(sampleBuffer)
        requestLock.unlock()
    }

    nonisolated func consumeAudioPCMBuffer(_ buffer: AVAudioPCMBuffer) {
        requestLock.lock()
        recognitionRequest?.append(buffer)
        backgroundAudioBufferCount += 1
        let count = backgroundAudioBufferCount
        requestLock.unlock()

        if count == 1 || count.isMultiple(of: 100) {
            PiPDiagnostics.shared.log(
                "Background AVAudioEngine input; buffers=\\(count); frames=\\(buffer.frameLength); sampleRate=\\(buffer.format.sampleRate); channels=\\(buffer.format.channelCount)"
            )
        }
    }

    /// Experimental fallback: feed Speech directly from AVAudioEngine while
    /// the app's AVCaptureSession is released for another camera app.
    func startBackgroundAudioEngineCapture() -> Bool {
        guard !isBackgroundAudioEngineRunning else {
            PiPDiagnostics.shared.log("Background AVAudioEngine already running; buffers=\\(backgroundAudioBufferCount)")
            return true
        }
        do {
            let audioSession = AVAudioSession.sharedInstance()
            PiPDiagnostics.shared.log(
                "Background AVAudioEngine setup; category=\\(audioSession.category.rawValue); mode=\\(audioSession.mode.rawValue); inputAvailable=\\(audioSession.isInputAvailable); routeInputs=[\\(audioSession.currentRoute.inputs.map { $0.portType.rawValue + ":" + $0.portName }.joined(separator: ","))]"
            )
            try audioSession.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.mixWithOthers, .allowBluetooth]
            )
            try audioSession.setActive(true)

            let input = backgroundAudioEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                PiPDiagnostics.shared.log("Background AVAudioEngine unavailable; invalid input format; sampleRate=\\(format.sampleRate); channels=\\(format.channelCount)")
                return false
            }
            requestLock.lock()
            backgroundAudioBufferCount = 0
            requestLock.unlock()
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                self?.consumeAudioPCMBuffer(buffer)
            }
            backgroundAudioEngine.prepare()
            try backgroundAudioEngine.start()
            isBackgroundAudioEngineRunning = true
            PiPDiagnostics.shared.log(
                "Background AVAudioEngine started; sampleRate=\\(format.sampleRate); channels=\\(format.channelCount); inputAvailable=\\(audioSession.isInputAvailable); routeInputs=[\\(audioSession.currentRoute.inputs.map { $0.portType.rawValue + ":" + $0.portName }.joined(separator: ","))]"
            )
            return true
        } catch {
            backgroundAudioEngine.inputNode.removeTap(onBus: 0)
            PiPDiagnostics.shared.log("Background AVAudioEngine start failed; error=\\(error.localizedDescription)")
            return false
        }
    }

    func stopBackgroundAudioEngineCapture() {
        guard isBackgroundAudioEngineRunning else { return }
        backgroundAudioEngine.inputNode.removeTap(onBus: 0)
        backgroundAudioEngine.stop()
        isBackgroundAudioEngineRunning = false
        PiPDiagnostics.shared.log("Background AVAudioEngine stopped")
    }

    private func beginRecognition() {
        guard shouldFollow, mode == .wordTracking, !source.text.isEmpty else { return }
        cleanupRecognition()
        generation &+= 1
        let currentGeneration = generation
        matcher.restartFromCurrentProgress()
        spokenAnchorPrefix = ""
        lastSpokenText = ""
        isStarting = true
        isListening = false

        let activeRecognizer = recognizer ?? SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
        guard let activeRecognizer else {
            fail(TextreamStrings.string("Speech recognition is not supported for the selected language.", comment: ""))
            return
        }
        recognizer = activeRecognizer
        guard activeRecognizer.isAvailable else {
            scheduleRestart(message: TextreamStrings.string("Speech recognizer is temporarily unavailable.", comment: ""))
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        let upcoming = String(source.text.dropFirst(matcher.matchStartOffset))
        let contextualWords: [String]
        if localeIdentifier.lowercased().replacingOccurrences(of: "_", with: "-").hasPrefix("zh") {
            let plainText = upcoming.replacingOccurrences(
                of: "\\[[^\\]]*\\]",
                with: " ",
                options: .regularExpression
            )
            let characters = Array(plainText.filter { $0.isLetter || $0.isNumber })
            var phrases: [String] = []
            for length in [2, 3, 4] where characters.count >= length {
                for start in stride(from: 0, through: characters.count - length, by: length) {
                    phrases.append(String(characters[start..<(start + length)]))
                }
            }
            contextualWords = Array(Set(phrases).prefix(50))
        } else {
            contextualWords = upcoming.split(separator: " ")
                .map { String($0).lowercased().filter { $0.isLetter || $0.isNumber } }
                .filter { $0.count >= 5 }
        }
        request.contextualStrings = contextualWords

        requestLock.lock()
        recognitionRequest = request
        requestLock.unlock()

        recognitionTask = activeRecognizer.recognitionTask(with: request) { [weak self] result, error in
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal == true
            let speechError = error as NSError?
            let errorCode = speechError?.code
            let errorMessage = speechError?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGeneration, self.shouldFollow else { return }
                if let transcript {
                    self.retryCount = 0
                    self.handleTranscript(transcript)
                }
                if let errorCode, let errorMessage {
                    let isExpectedTimeout = errorCode == 1110 || errorCode == 216
                    if isExpectedTimeout {
                        self.retryCount = 0
                        self.beginRecognition()
                    } else {
                        self.scheduleRestart(message: errorMessage)
                    }
                } else if isFinal {
                    self.retryCount = 0
                    self.beginRecognition()
                }
            }
        }

        isStarting = false
        isListening = true
        startPreemptiveRestartTimer()
    }

    private func handleTranscript(_ fullTranscript: String) {
        guard Date().timeIntervalSince(lastJumpAt) > 0.3 else { return }
        lastSpokenText = fullTranscript
        var transcript = fullTranscript
        if !spokenAnchorPrefix.isEmpty {
            let commonPrefixLength = zip(spokenAnchorPrefix, fullTranscript)
                .prefix(while: { $0 == $1 })
                .count
            let trimLength = min(
                fullTranscript.count,
                max(commonPrefixLength, spokenAnchorPrefix.count - 24)
            )
            transcript = String(fullTranscript.dropFirst(trimLength))
        }
        guard !transcript.isEmpty else { return }
        recognizedCharacterCount = matcher.match(transcript: transcript)
    }

    private func scheduleRestart(message: String) {
        guard shouldFollow, mode == .wordTracking else { return }
        if retryCount >= 10 {
            fail(String(format: TextreamStrings.string("Speech recognition stopped: %@", comment: ""), message))
            return
        }
        retryCount += 1
        isListening = false
        isStarting = true
        pendingRestart?.cancel()
        let expectedGeneration = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.shouldFollow, self.generation == expectedGeneration else { return }
            self.beginRecognition()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + min(Double(retryCount) * 0.35, 1.5), execute: work)
    }

    private func startPreemptiveRestartTimer() {
        restartTimer?.invalidate()
        restartTimer = Timer.scheduledTimer(withTimeInterval: 55, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.shouldFollow else { return }
                self.beginRecognition()
            }
        }
    }

    private func cleanupRecognition() {
        pendingRestart?.cancel()
        pendingRestart = nil
        restartTimer?.invalidate()
        restartTimer = nil
        generation &+= 1
        requestLock.lock()
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        requestLock.unlock()
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func fail(_ message: String) {
        shouldFollow = false
        isListening = false
        isStarting = false
        isSpeaking = false
        errorMessage = message
        cleanupRecognition()
    }

    /// Select a recognizer locale that matches the script. The original app
    /// defaulted to en-US, which made Chinese scripts impossible to follow
    /// unless users found and changed the language picker themselves.
    private static func resolvedLocaleIdentifier(for text: String, preferred: String) -> String {
        let scalars = Array(text.unicodeScalars)
        let hanCount = scalars.filter { scalar in
            (0x3400...0x4DBF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
                || (0x20000...0x2FA1F).contains(scalar.value)
        }.count
        let kanaCount = scalars.filter { scalar in
            (0x3040...0x30FF).contains(scalar.value)
                || (0x31F0...0x31FF).contains(scalar.value)
        }.count

        let languageCode: String
        if kanaCount > 0 {
            languageCode = "ja"
        } else if hanCount > 0 {
            languageCode = "zh"
        } else {
            return preferred
        }

        let candidates = SFSpeechRecognizer.supportedLocales().filter {
            $0.language.languageCode?.identifier == languageCode
        }
        guard !candidates.isEmpty else { return preferred }

        if languageCode == "zh" {
            if let simplified = candidates.first(where: {
                $0.language.script?.identifier == "Hans"
                    || ["zh-cn", "zh-hans-cn"].contains($0.identifier.lowercased().replacingOccurrences(of: "_", with: "-"))
            }) {
                return simplified.identifier
            }
        }
        return candidates.first?.identifier ?? preferred
    }

    // Speech invokes its authorization completion on an arbitrary queue. Keep
    // the continuation bridge nonisolated so Swift does not attach MainActor
    // preconditions to the imported callback closure.
    nonisolated private static func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }
}
