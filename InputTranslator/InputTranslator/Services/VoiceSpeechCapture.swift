import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import Speech

// The producer owns each copy and hands it to one audio conversion task.
nonisolated struct VoiceAudioBuffer: @unchecked Sendable {
    let pcm: AVAudioPCMBuffer
}

@available(macOS 26, *)
@MainActor final class VoiceSpeechCapture: VoiceAudioSession {
    typealias AudioStream = AsyncThrowingStream<VoiceAudioBuffer, Error>

    private let analyzer: SpeechAnalyzer
    private var tasks: [Task<Void, Never>] = []
    private var closeInput: (() -> Void)?

    private init(analyzer: SpeechAnalyzer) {
        self.analyzer = analyzer
    }

    static func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    static func microphone(language: TranslationLanguage, receive: @escaping @MainActor (VoiceSpeechEvent) -> Void,
                           failure: @escaping @MainActor (Error) -> Void) async throws -> VoiceSpeechCapture {
        guard SpeechTranscriber.isAvailable else { throw VoiceFailure.unavailable }
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw VoiceFailure.microphone }
        try Task.checkCancellation()
        let engine = AVAudioEngine()
        let microphone = engine.inputNode
        let format = microphone.outputFormat(forBus: 0)
        let (audio, continuation) = AudioStream.makeStream(bufferingPolicy: .bufferingOldest(32))
        let capture = try await start(language: language, format: format, audio: audio, receive: receive, failure: failure)
        do {
            try Task.checkCancellation()
            microphone.installTap(onBus: 0, bufferSize: 1024, format: nil, block: audioTap(continuation))
            let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                   object: engine, queue: .main) { _ in
                continuation.finish(throwing: VoiceFailure.audioInterrupted)
            }
            capture.closeInput = {
                NotificationCenter.default.removeObserver(observer)
                microphone.removeTap(onBus: 0)
                engine.stop()
                continuation.finish()
            }
            engine.prepare()
            try engine.start()
            return capture
        } catch {
            capture.stop()
            throw error
        }
    }

    static func supportedLocale(for language: TranslationLanguage) async -> Locale? {
        if let direct = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language.id)) {
            return direct
        }
        let targetCode = language.localeLanguage.languageCode
        let targetScript = language.localeLanguage.script
        let supported = await SpeechTranscriber.supportedLocales
        if let targetCode, let targetScript,
           let matched = supported.first(where: {
               $0.language.languageCode == targetCode && $0.language.script == targetScript
           }) {
            return matched
        }
        if let targetCode,
           let matched = supported.first(where: { $0.language.languageCode == targetCode }) {
            return matched
        }
        return await SpeechTranscriber.supportedLocale(equivalentTo: .current)
    }

    static func start(language: TranslationLanguage, format: AVAudioFormat, audio: AudioStream,
                      receive: @escaping @MainActor (VoiceSpeechEvent) -> Void,
                      failure: @escaping @MainActor (Error) -> Void) async throws -> VoiceSpeechCapture {
        guard SpeechTranscriber.isAvailable,
              let locale = await supportedLocale(for: language) else {
            throw VoiceFailure.unavailable
        }
        guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceFailure.audioFormat }
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: .medium), reportResults: true)
        let modules: [any SpeechModule] = [transcriber, detector]
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            try await request.downloadAndInstall()
        }
        try Task.checkCancellation()
        guard let analysisFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: format) else {
            throw VoiceFailure.audioFormat
        }
        let analyzer = SpeechAnalyzer(modules: modules)
        try await analyzer.prepareToAnalyze(in: analysisFormat)
        try Task.checkCancellation()
        let (input, writer) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(32))
        try await analyzer.start(inputSequence: input)

        let capture = VoiceSpeechCapture(analyzer: analyzer)
        capture.tasks = [
            Task {
                do {
                    for try await result in transcriber.results {
                        if let range = Self.timeRange(result.range) {
                            receive(.transcript(String(result.text.characters), range: range, final: result.isFinal))
                        }
                    }
                } catch where !Task.isCancelled { failure(error) } catch { }
            },
            Task {
                do {
                    for try await result in detector.results {
                        if let range = Self.timeRange(result.range) {
                            receive(.activity(speaking: result.speechDetected, range: range))
                        }
                    }
                } catch where !Task.isCancelled { failure(error) } catch { }
            },
            Task {
                do {
                    try await Self.feed(audio, inputFormat: format, outputFormat: analysisFormat,
                                        writer: writer, receive: receive)
                    if !Task.isCancelled { failure(VoiceFailure.audioInterrupted) }
                } catch where !Task.isCancelled { failure(error) } catch { }
            }
        ]
        return capture
    }

    func stop() {
        closeInput?()
        closeInput = nil
        for task in tasks { task.cancel() }
        tasks = []
        Task { [analyzer] in await analyzer.cancelAndFinishNow() }
    }

    private static func timeRange(_ range: CMTimeRange) -> Range<TimeInterval>? {
        let start = range.start.seconds
        let end = range.end.seconds
        return start.isFinite && end.isFinite && start < end ? start..<end : nil
    }

    nonisolated private static func audioTap(_ continuation: AudioStream.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
                continuation.finish(throwing: VoiceFailure.audioFormat)
                return
            }
            copy.frameLength = buffer.frameLength
            let input = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let output = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for (source, destination) in zip(input, output) {
                if let from = source.mData, let to = destination.mData {
                    memcpy(to, from, Int(source.mDataByteSize))
                }
            }
            if case .dropped = continuation.yield(VoiceAudioBuffer(pcm: copy)) {
                continuation.finish(throwing: VoiceFailure.audioInterrupted)
            }
        }
    }

    @concurrent private static func feed(_ audio: AudioStream, inputFormat: AVAudioFormat,
                                        outputFormat: AVAudioFormat, writer: AsyncStream<AnalyzerInput>.Continuation,
                                        receive: @escaping @MainActor (VoiceSpeechEvent) -> Void) async throws {
        defer { writer.finish() }
        let needsConversion = inputFormat != outputFormat
        let converter = needsConversion ? AVAudioConverter(from: inputFormat, to: outputFormat) : nil
        guard !needsConversion || converter != nil else { throw VoiceFailure.audioFormat }
        var frames: Int64 = 0
        var quietLevel = 0.002
        var lastLevelEmit = ContinuousClock.now - .seconds(1)
        for try await input in audio {
            try Task.checkCancellation()
            guard input.pcm.format == inputFormat else { throw VoiceFailure.audioInterrupted }
            let output: AVAudioPCMBuffer
            if let converter {
                output = try convert(input, with: converter, format: outputFormat)
            } else {
                output = input.pcm
            }
            guard output.frameLength > 0 else { continue }
            let time = CMTime(value: frames, timescale: Int32(outputFormat.sampleRate))
            frames += Int64(output.frameLength)
            if case .dropped = writer.yield(AnalyzerInput(buffer: output, bufferStartTime: time)) {
                throw VoiceFailure.audioInterrupted
            }
            let level = audioLevel(input.pcm)
            let audible = level > max(0.008, quietLevel * 4)
            if !audible { quietLevel = 0.98 * quietLevel + 0.02 * level }
            await receive(.activity(speaking: audible, range: time.seconds..<(Double(frames) / outputFormat.sampleRate)))
            let now = ContinuousClock.now
            if now - lastLevelEmit >= .milliseconds(60) {
                lastLevelEmit = now
                let normalized = pow(min(1, max(0, (level - quietLevel) / 0.08)), 0.65)
                await receive(.level(normalized))
            }
        }
    }

    nonisolated private static func audioLevel(_ buffer: AVAudioPCMBuffer) -> Double {
        let channels = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        let count = Int(buffer.frameLength) * channels
        guard count > 0 else { return 0 }
        let indices = stride(from: 0, to: count, by: 3)
        func rms<T>(_ samples: UnsafePointer<T>, normalized: (T) -> Double) -> Double {
            let squared = indices.reduce(0.0) { sum, index in
                let sample = normalized(samples[index])
                return sum + sample * sample
            }
            return sqrt(squared / Double((count + 2) / 3))
        }
        if let samples = buffer.floatChannelData { return rms(UnsafePointer(samples[0])) { Double($0) } }
        if let samples = buffer.int16ChannelData { return rms(UnsafePointer(samples[0])) { Double($0) / 32768 } }
        if let samples = buffer.int32ChannelData { return rms(UnsafePointer(samples[0])) { Double($0) / 2147483648 } }
        return 0
    }

    nonisolated private static func convert(_ input: VoiceAudioBuffer, with converter: AVAudioConverter,
                                            format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let ratio = format.sampleRate / input.pcm.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.pcm.frameLength) * ratio)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw VoiceFailure.audioFormat
        }
        var error: NSError?
        let source = OneAudioBuffer(input.pcm)
        let status = converter.convert(to: output, error: &error) { _, result in source.take(result) }
        if status == .error { throw error ?? VoiceFailure.audioFormat as NSError }
        return output
    }

    // AVAudioConverter asks for input synchronously on the conversion task.
    nonisolated private final class OneAudioBuffer: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?

        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

        func take(_ result: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
            let next = buffer
            buffer = nil
            result.pointee = next == nil ? .noDataNow : .haveData
            return next
        }
    }
}
