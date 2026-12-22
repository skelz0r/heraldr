import Foundation
import Observation

@MainActor
@Observable
final class Dictation {
    enum Phase: Equatable {
        case idle
        case preparing
        case recording
        case finishing
    }

    enum BackgroundOutcome: Equatable {
        case unaffected
        case abandoned
        case finished(String?)
    }

    private(set) var phase: Phase = .idle
    private(set) var finalizedText = ""
    private(set) var volatileText = ""
    private(set) var startedAt: Date?
    private(set) var level: Float = 0
    private(set) var interrupted = false
    private(set) var failure: (any Error)?

    private var listener: (any SpeechListener)?
    private var resultsTask: Task<Void, Never>?

    var transcript: String {
        (finalizedText + volatileText).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func start(with listener: any SpeechListener, locale: Locale, vocabulary: [String] = []) async throws {
        guard phase == .idle else { return }
        phase = .preparing
        self.listener = listener
        interrupted = false
        failure = nil
        finalizedText = ""
        volatileText = ""
        do {
            try await listener.prepare(locale: locale, vocabulary: vocabulary)
            guard isCurrent(listener) else { return }
            try listen(to: listener)
        } catch {
            guard isCurrent(listener) else { return }
            teardown()
            await listener.cancel()
            throw error
        }
    }

    func stop() async -> String? {
        guard phase == .recording, let listener else { return nil }
        phase = .finishing
        listener.stopMicrophone()
        await listener.finish()
        await resultsTask?.value
        guard isCurrent(listener) else { return nil }
        let text = transcript
        teardown()
        return text
    }

    func cancel() async {
        guard let listener else { return }
        listener.stopMicrophone()
        resultsTask?.cancel()
        teardown()
        finalizedText = ""
        volatileText = ""
        await listener.cancel()
    }

    func enterBackground() async -> BackgroundOutcome {
        switch phase {
        case .recording:
            return .finished(await stop())
        case .preparing:
            await cancel()
            return .abandoned
        case .idle, .finishing:
            return .unaffected
        }
    }

    private func isCurrent(_ listener: any SpeechListener) -> Bool {
        self.listener === listener
    }

    private func listen(to listener: any SpeechListener) throws {
        let results = try listener.listen { [weak self, weak listener] event in
            guard let self, let listener, isCurrent(listener) else { return }
            handle(event)
        }
        resultsTask = Task { [weak self, weak listener] in
            do {
                for try await result in results {
                    guard let self, let listener, isCurrent(listener) else { return }
                    receive(result)
                }
            } catch {
                guard let self, let listener, isCurrent(listener) else { return }
                failure = error
            }
            guard let self, let listener, isCurrent(listener) else { return }
            interrupt()
        }
        startedAt = .now
        phase = .recording
    }

    private func handle(_ event: ListeningEvent) {
        switch event {
        case .level(let level): self.level = level
        case .interrupted: interrupt()
        }
    }

    private func interrupt() {
        guard phase == .recording else { return }
        interrupted = true
    }

    private func receive(_ heard: HeardText) {
        if heard.isFinal {
            finalizedText += heard.text
            volatileText = ""
        } else {
            volatileText = heard.text
        }
    }

    private func teardown() {
        listener = nil
        resultsTask = nil
        startedAt = nil
        level = 0
        phase = .idle
    }
}
