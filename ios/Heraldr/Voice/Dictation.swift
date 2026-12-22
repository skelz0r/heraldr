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

    private(set) var phase: Phase = .idle
    private(set) var finalizedText = ""
    private(set) var volatileText = ""
    private(set) var startedAt: Date?
    private(set) var level: Float = 0

    private var listener: (any SpeechListener)?
    private var resultsTask: Task<Void, Never>?

    var transcript: String {
        (finalizedText + volatileText).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func start(with listener: any SpeechListener, locale: Locale, vocabulary: [String] = []) async throws {
        guard phase == .idle else { return }
        phase = .preparing
        self.listener = listener
        finalizedText = ""
        volatileText = ""
        do {
            try await listener.prepare(locale: locale, vocabulary: vocabulary)
            try listen(to: listener)
        } catch {
            await listener.cancel()
            teardown()
            throw error
        }
    }

    func stop() async -> String {
        guard phase == .recording, let listener else { return transcript }
        phase = .finishing
        listener.stopMicrophone()
        await listener.finish()
        await resultsTask?.value
        let text = transcript
        teardown()
        return text
    }

    func cancel() async {
        await listener?.cancel()
        resultsTask?.cancel()
        teardown()
    }

    private func listen(to listener: any SpeechListener) throws {
        let results = try listener.listen { [weak self] event in
            self?.handle(event)
        }
        resultsTask = Task { [weak self] in
            do {
                for try await result in results {
                    self?.receive(result)
                }
            } catch {}
        }
        startedAt = .now
        phase = .recording
    }

    private func handle(_ event: ListeningEvent) {
        switch event {
        case .level(let level): self.level = level
        case .interrupted: break
        }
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
