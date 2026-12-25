import XCTest
@testable import InputTranslator

@MainActor final class VoiceConversationTests: XCTestCase {
    private final class AudioSession: VoiceAudioSession {
        var receive: ((VoiceSpeechEvent) -> Void)?

        func stop() { receive = nil }
        func emit(_ event: VoiceSpeechEvent) { receive?(event) }
    }

    private func wait(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testUnrestrictedDictationStreamsIntoComposerAndSupportsEditsPauseClearAndStop() async throws {
        let voice = VoiceConversation()
        var streamed: [String] = []
        voice.onDraftChange = { streamed.append($0) }
        let firstAudio = AudioSession()
        let secondAudio = AudioSession()
        var sessions = [firstAudio, secondAudio]
        let english = TranslationLanguage("en")

        voice.start(pair: TranslationPair(source: english, target: english), initialText: "Context:", capture: { receive, _ in
            let session = try XCTUnwrap(sessions.first)
            sessions.removeFirst()
            session.receive = receive
            return session
        })
        defer { voice.stop() }
        try await wait { voice.recording }
        XCTAssertEqual(voice.status, L10n.text("正在听…"))

        firstAudio.emit(.activity(speaking: true, range: 0..<1))
        firstAudio.emit(.transcript("check build", range: 0..<1, final: false))
        XCTAssertEqual(streamed.last, "Context: check build")
        firstAudio.emit(.transcript("check build.", range: 0..<1, final: true))
        XCTAssertEqual(streamed.last, "Context: check build.")

        // Manual edits replace the buffer and ignore older ranges.
        voice.replaceDraft("Edited:")
        firstAudio.emit(.transcript("check build.", range: 0..<1, final: true))
        XCTAssertEqual(voice.draft, "Edited:")
        firstAudio.emit(.transcript("run tests", range: 1.5..<2.5, final: true))
        XCTAssertEqual(streamed.last, "Edited: run tests")

        // Pause and resume preserve the latest editor text and ignore stale events from prior session.
        let staleReceive = firstAudio.receive
        voice.pause()
        XCTAssertFalse(voice.recording)
        XCTAssertTrue(voice.canResume)
        XCTAssertEqual(voice.level, 0)
        voice.resume(keeping: "Edited: run tests.")
        try await wait { voice.recording }
        staleReceive?(.transcript("Stale speech.", range: 3..<4, final: true))
        XCTAssertEqual(voice.draft, "Edited: run tests.")
        secondAudio.emit(.transcript("Then ship.", range: 0..<1, final: true))
        XCTAssertEqual(streamed.last, "Edited: run tests. Then ship.")

        // Clearing after paste starts fresh without stopping recording.
        voice.clearDraft()
        XCTAssertEqual(voice.draft, "")
        secondAudio.emit(.transcript("Next prompt.", range: 1.5..<2.5, final: true))
        XCTAssertEqual(streamed.last, "Next prompt.")

        // Stopping clears voice strip state without wiping the streamed editor text.
        voice.stop()
        XCTAssertFalse(voice.active)
        XCTAssertNil(voice.status)
        XCTAssertEqual(voice.draft, "")
        XCTAssertEqual(voice.level, 0)
        XCTAssertEqual(streamed.last, "Next prompt.")
    }

    func testUnrestrictedDictationRestartsCaptureWhenLanguageChanges() async throws {
        let voice = VoiceConversation()
        var streamed: [String] = []
        voice.onDraftChange = { streamed.append($0) }
        let firstAudio = AudioSession()
        let secondAudio = AudioSession()
        let chinese = TranslationLanguage("zh-Hans")
        let english = TranslationLanguage("en")

        voice.start(pair: TranslationPair(source: chinese, target: english), capture: { receive, _ in
            firstAudio.receive = receive
            return firstAudio
        })
        defer { voice.stop() }
        try await wait { voice.recording }
        firstAudio.emit(.transcript("你好", range: 0..<1, final: true))
        XCTAssertEqual(streamed.last, "你好")

        voice.updateLanguagePair(TranslationPair(source: english, target: chinese)) { receive, _ in
            secondAudio.receive = receive
            return secondAudio
        }
        try await wait { secondAudio.receive != nil && voice.recording }
        XCTAssertNil(firstAudio.receive)
        secondAudio.emit(.transcript("world", range: 0..<1, final: true))
        XCTAssertEqual(streamed.last, "你好 world")
    }

    func testUnrestrictedDictationAutoStopsAfterIdleTimeoutWhilePreservingDraft() async throws {
        let voice = VoiceConversation(timing: .init(idleTimeout: .milliseconds(80)))
        var streamed: [String] = []
        voice.onDraftChange = { streamed.append($0) }
        let audio = AudioSession()
        let english = TranslationLanguage("en")

        voice.start(pair: TranslationPair(source: english, target: english), capture: { receive, _ in
            audio.receive = receive
            return audio
        })
        defer { voice.stop() }
        try await wait { voice.recording }

        try await Task.sleep(for: .milliseconds(45))
        audio.emit(.activity(speaking: true, range: 0..<0.5))
        audio.emit(.transcript("Keep this draft.", range: 0..<0.5, final: true))
        try await Task.sleep(for: .milliseconds(45))
        XCTAssertTrue(voice.recording)

        try await wait { !voice.active }
        XCTAssertFalse(voice.recording)
        XCTAssertFalse(voice.requiresAttention)
        XCTAssertEqual(voice.status, L10n.text("长时间未检测到语音，已自动停止。"))
        XCTAssertEqual(streamed.last, "Keep this draft.")
    }

    func testAudioLevelUpdatesAndMicrophoneFailureOffersSettings() async throws {
        let voice = VoiceConversation()
        let audio = AudioSession()
        let english = TranslationLanguage("en")

        voice.start(pair: TranslationPair(source: english, target: english), capture: { receive, _ in
            audio.receive = receive
            return audio
        })
        try await wait { voice.recording }
        audio.emit(.level(0.8))
        XCTAssertGreaterThan(voice.level, 0.4)
        voice.stop()
        XCTAssertEqual(voice.level, 0)

        voice.start(pair: TranslationPair(source: english, target: english), capture: { _, _ in
            throw VoiceFailure.microphone
        })
        try await wait { voice.requiresAttention }
        XCTAssertTrue(voice.offersMicrophoneSettings)
        XCTAssertEqual(voice.status, VoiceFailure.microphone.errorDescription)
        voice.clearStatus()
        XCTAssertFalse(voice.offersMicrophoneSettings)
        XCTAssertNil(voice.status)
    }

    func testVoiceHotkeyDefaultsAndPersistsInSettings() throws {
        let suiteName = "VoiceHotkeyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = AppSettings(defaults: defaults, preferredLanguage: "zh-Hans")
        XCTAssertEqual(initial.voiceHotkey, .voiceInput)

        let custom = Hotkey(keyCode: 9, modifiers: 0x0900, keyLabel: "V")
        initial.saveVoiceHotkey(custom)

        let reloaded = AppSettings(defaults: defaults, preferredLanguage: "zh-Hans")
        XCTAssertEqual(reloaded.voiceHotkey, custom)
    }
}
