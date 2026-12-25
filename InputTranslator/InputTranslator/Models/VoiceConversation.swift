import AppKit
import Combine

nonisolated enum VoiceSpeechEvent: Sendable {
    case activity(speaking: Bool, range: Range<TimeInterval>)
    case transcript(String, range: Range<TimeInterval>, final: Bool)
    case level(Double)
}

@MainActor protocol VoiceAudioSession: AnyObject {
    func stop()
}

@MainActor final class VoiceConversation: ObservableObject {
    nonisolated struct Timing: Sendable {
        var idleTimeout: Duration = .seconds(300)
    }

    typealias Capture = (@escaping @MainActor (VoiceSpeechEvent) -> Void,
                         @escaping @MainActor (Error) -> Void) async throws -> any VoiceAudioSession

    private struct Segment {
        let text: String
        let range: Range<TimeInterval>
        let final: Bool
    }

    @Published private(set) var active = false
    @Published private(set) var recording = false
    @Published private(set) var paused = false
    @Published private(set) var level: Double = 0
    @Published private(set) var draft = ""
    @Published private(set) var status: String?
    @Published private(set) var requiresAttention = false
    @Published private(set) var offersMicrophoneSettings = false
    var onDraftChange: ((String) -> Void)?

    private let timing: Timing
    private var sessionID = UUID()
    private var captureID = UUID()
    private var pair: TranslationPair?
    private var capture: (any VoiceAudioSession)?
    private var makeCapture: Capture?
    private var startTask: Task<Void, Never>?
    private var idleTimeoutTask: Task<Void, Never>?
    private var segments: [Segment] = []
    private var draftPrefix = ""
    private var speechEnd: TimeInterval = 0
    private var consumedThrough: TimeInterval = 0

    init(timing: Timing = Timing()) {
        self.timing = timing
    }

    var canResume: Bool { active && paused }

    func start(pair: TranslationPair, initialText: String = "", capture makeCapture: @escaping Capture) {
        guard !active else { return }
        active = true
        requiresAttention = false
        offersMicrophoneSettings = false
        status = L10n.text("正在准备语音输入…")
        resetTranscript(keeping: initialText)
        self.pair = pair
        self.makeCapture = makeCapture
        let id = sessionID
        startTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.startCapture()
            } catch {
                guard self.sessionID == id else { return }
                self.stop(with: error)
            }
        }
    }

    func pause() {
        guard recording else { return }
        stopCapture()
        paused = true
        updateStatus()
    }

    func resume(keeping text: String? = nil) {
        guard canResume else { return }
        resetTranscript(keeping: text ?? draft)
        paused = false
        status = L10n.text("正在准备语音输入…")
        let id = sessionID
        startTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.startCapture()
            } catch {
                guard self.sessionID == id else { return }
                self.stop(with: error)
            }
        }
    }

    func replaceDraft(_ text: String) {
        guard active else { return }
        let latestEnd = max(speechEnd, segments.last?.range.upperBound ?? 0)
        consumedThrough = max(consumedThrough, latestEnd)
        segments = []
        draftPrefix = text
        draft = text
    }

    func clearDraft() {
        replaceDraft("")
    }

    func clearStatus() {
        guard !active else { return }
        status = nil
        requiresAttention = false
        offersMicrophoneSettings = false
        draft = ""
    }

    func updateLanguagePair(_ pair: TranslationPair, capture makeCapture: @escaping Capture) {
        guard active, self.pair != pair else { return }
        self.pair = pair
        self.makeCapture = makeCapture
        guard recording || startTask != nil else { return }
        let currentDraft = draft
        startTask?.cancel()
        startTask = nil
        stopCapture()
        resetTranscript(keeping: currentDraft)
        status = L10n.text("正在准备语音输入…")
        let id = sessionID
        startTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.startCapture()
            } catch {
                guard self.sessionID == id else { return }
                self.stop(with: error)
            }
        }
    }

    func stop(with error: Error? = nil) {
        sessionID = UUID()
        startTask?.cancel()
        startTask = nil
        stopCapture()
        makeCapture = nil
        active = false
        paused = false
        if error == nil {
            draftPrefix = ""
            draft = ""
            segments = []
        }
        requiresAttention = error != nil
        offersMicrophoneSettings = (error as? VoiceFailure) == .microphone
        status = error?.localizedDescription
    }

    private func startCapture() async throws {
        guard let makeCapture else { return }
        let id = UUID()
        captureID = id
        let session = try await makeCapture({ [weak self] event in
            guard let self, self.captureID == id else { return }
            self.receive(event)
        }, { [weak self] error in
            guard let self, self.captureID == id else { return }
            self.stop(with: error)
        })
        guard captureID == id, !Task.isCancelled else { session.stop(); return }
        capture = session
        recording = true
        startTask = nil
        resetIdleTimeout()
        updateStatus()
    }

    private func stopCapture() {
        idleTimeoutTask?.cancel()
        idleTimeoutTask = nil
        captureID = UUID()
        capture?.stop()
        capture = nil
        recording = false
        level = 0
    }

    private func resetIdleTimeout() {
        idleTimeoutTask?.cancel()
        idleTimeoutTask = nil
        guard recording, timing.idleTimeout > .zero else { return }
        let id = sessionID
        let timeout = timing.idleTimeout
        idleTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.sessionID == id, self.recording else { return }
            self.stopForIdle()
        }
    }

    private func stopForIdle() {
        stop()
        status = L10n.text("长时间未检测到语音，已自动停止。")
    }

    private func resetTranscript(keeping text: String) {
        draftPrefix = text
        draft = text
        segments = []
        speechEnd = 0
        consumedThrough = 0
    }

    private func receive(_ event: VoiceSpeechEvent) {
        switch event {
        case .activity(let speaking, let range):
            if speaking {
                resetIdleTimeout()
                if range.upperBound > speechEnd { speechEnd = range.upperBound }
            }
        case .transcript(let text, let range, let final):
            guard !range.isEmpty, range.upperBound > consumedThrough else { return }
            if !text.isEmpty { resetIdleTimeout() }
            guard final || !segments.contains(where: { $0.final && $0.range.overlaps(range) }) else { return }
            segments.removeAll { $0.range.overlaps(range) }
            if !text.isEmpty { segments.append(Segment(text: text, range: range, final: final)) }
            segments.sort { $0.range.lowerBound < $1.range.lowerBound }
            updateDraft()
        case .level(let value):
            guard recording else { return }
            let clamped = max(0, min(1, value))
            level = level * 0.4 + clamped * 0.6
        }
    }

    private func updateDraft() {
        let language = pair?.source.localeLanguage.languageCode?.identifier
        let separatesWords = !["zh", "ja", "th", "lo", "my", "km"].contains(language)
        var text = draftPrefix
        for segment in segments {
            if separatesWords, let previous = text.last, !previous.isWhitespace,
               let next = segment.text.first, next.isLetter || next.isNumber {
                text += " "
            }
            text += segment.text
        }
        let updated = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard updated != draft else { return }
        draft = updated
        onDraftChange?(updated)
    }

    private func updateStatus() {
        if paused {
            status = L10n.text("语音已暂停。")
        } else {
            status = L10n.text("正在听…")
        }
    }
}

nonisolated enum VoiceFailure: LocalizedError, Equatable {
    case unavailable, microphone, audioFormat, audioInterrupted

    var errorDescription: String? {
        switch self {
        case .unavailable: L10n.text("这台 Mac 或当前原文语言暂不支持持续语音转写。")
        case .microphone: L10n.text("请在系统设置中允许 InputTranslator 使用麦克风。")
        case .audioFormat, .audioInterrupted: L10n.text("麦克风输入中断。请检查设备后重新开启语音。")
        }
    }
}
