@preconcurrency import AVFoundation
import Foundation
import Speech

enum DictationError: Error, LocalizedError {
    case microphoneDenied
    case localeUnsupported
    case noAudioFormat
    case audioEngine(String)
    case noMicrophone
    case step(String, any Error)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            "Microphone access denied: allow it in Settings"
        case .localeUnsupported:
            "Transcription in this language is not available on this iPhone"
        case .noAudioFormat:
            "No audio format compatible with transcription"
        case .audioEngine(let detail):
            "Microphone unavailable: \(detail)"
        case .noMicrophone:
            "No microphone available"
        case .step(let step, let error as DictationError):
            "\(step): \(error.localizedDescription)"
        case .step(let step, let error):
            "\(step): \(error.localizedDescription) (\((error as NSError).domain) \((error as NSError).code))"
        }
    }
}

@MainActor
final class MicrophoneListener: SpeechListener {
    private var analyzer: SpeechAnalyzer?
    private var feeder: AudioFeeder?
    private var engine: AVAudioEngine?
    private var inputFormat: AVAudioFormat?
    private var results: AsyncThrowingStream<HeardText, any Error>?
    private var reportLevel: (@MainActor @Sendable (Float) -> Void)?
    private var sessionActive = false
    private var cancelled = false
    private var observers: [any NSObjectProtocol] = []

    func prepare(locale requested: Locale, vocabulary: [String]) async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw DictationError.microphoneDenied }
        try ensureNotCancelled()

        let module: any SpeechModule
        if SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) {
            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            module = transcriber
            results = Self.stream(transcriber.results) { HeardText(String($0.text.characters), isFinal: $0.isFinal) }
        } else if let locale = await DictationTranscriber.supportedLocale(equivalentTo: requested) {
            let transcriber = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
            module = transcriber
            results = Self.stream(transcriber.results) { HeardText(String($0.text.characters), isFinal: $0.isFinal) }
        } else {
            throw DictationError.localeUnsupported
        }

        try await Self.step("Downloading the transcription model") {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await request.downloadAndInstall()
            }
        }

        try ensureNotCancelled()
        try Self.step("Setting up the audio session") {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            sessionActive = true
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        }

        let engine = AVAudioEngine()
        self.engine = engine
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        self.inputFormat = inputFormat
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw DictationError.noMicrophone }
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: inputFormat) else {
            throw DictationError.noAudioFormat
        }
        try ensureNotCancelled()
        let feeder = try Self.step("Converting audio") {
            try AudioFeeder(from: inputFormat, to: analyzerFormat) { [weak self] level in
                Task { @MainActor in self?.reportLevel?(level) }
            }
        }
        self.feeder = feeder
        let analyzer = SpeechAnalyzer(modules: [module])
        self.analyzer = analyzer
        try await Self.step("Starting transcription") {
            if !vocabulary.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = vocabulary
                try? await analyzer.setContext(context)
            }
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
            try await analyzer.start(inputSequence: feeder.stream)
        }
    }

    func listen(onEvent: @escaping @MainActor @Sendable (ListeningEvent) -> Void) throws -> AsyncThrowingStream<HeardText, any Error> {
        guard let engine, let feeder, let inputFormat, let results else { throw DictationError.noMicrophone }
        reportLevel = { onEvent(.level($0)) }
        observeInterruptions(of: engine) { onEvent(.interrupted) }
        feeder.attach(to: engine.inputNode, format: inputFormat)
        engine.prepare()
        try Self.step("Starting the microphone") {
            try engine.start()
        }
        return results
    }

    func stopMicrophone() {
        reportLevel = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        guard sessionActive else { return }
        sessionActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func finish() async {
        feeder?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
    }

    func cancel() async {
        cancelled = true
        stopMicrophone()
        feeder?.finish()
        await analyzer?.cancelAndFinishNow()
    }

    private func ensureNotCancelled() throws {
        if cancelled { throw CancellationError() }
    }

    private func observeInterruptions(of engine: AVAudioEngine, onInterruption: @escaping @MainActor @Sendable () -> Void) {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { notification in
                let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
                guard type == .began else { return }
                Task { @MainActor in onInterruption() }
            },
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
                Task { @MainActor in onInterruption() }
            },
        ]
    }

    private static func step<T>(_ name: String, _ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch {
            throw DictationError.step(name, error)
        }
    }

    private static func step<T>(_ name: String, _ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            throw DictationError.step(name, error)
        }
    }

    private static func stream<Results: AsyncSequence & Sendable>(
        _ results: Results,
        _ transform: @escaping @Sendable (Results.Element) -> HeardText
    ) -> AsyncThrowingStream<HeardText, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await element in results {
                        continuation.yield(transform(element))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private final class AudioFeeder: @unchecked Sendable {
    let stream: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let converter: AVAudioConverter?
    private let outputFormat: AVAudioFormat
    private let reportLevel: @Sendable (Float) -> Void

    init(from inputFormat: AVAudioFormat, to outputFormat: AVAudioFormat, reportLevel: @escaping @Sendable (Float) -> Void) throws {
        (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.outputFormat = outputFormat
        self.reportLevel = reportLevel
        if inputFormat == outputFormat {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                throw DictationError.noAudioFormat
            }
            converter.primeMethod = .none
            self.converter = converter
        }
    }

    func attach(to input: AVAudioInputNode, format: AVAudioFormat) {
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [self] buffer, _ in
            feed(buffer)
        }
    }

    private func feed(_ buffer: AVAudioPCMBuffer) {
        reportLevel(Self.level(of: buffer))
        guard let converter else {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
        guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let input = buffer
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        if error == nil, converted.frameLength > 0 {
            continuation.yield(AnalyzerInput(buffer: converted))
        }
    }

    func finish() {
        continuation.finish()
    }

    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) {
            sum += samples[index] * samples[index]
        }
        let rms = (sum / Float(buffer.frameLength)).squareRoot()
        return min(1, rms * 12)
    }
}
