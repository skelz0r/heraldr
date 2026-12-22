import Foundation
import Testing

@testable import Heraldr

@MainActor
@Suite("Dictation cut short")
struct DictationCutShortTests {
    private let dictation = Dictation()
    private let listener = FakeSpeechListener(heard: "Fix the invoices export")

    private func start(with listener: FakeSpeechListener) async throws {
        try await dictation.start(with: listener, locale: Locale(identifier: "en_US"))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
    }

    @Test("Cancel while the microphone is being prepared: it never opens and nothing is kept")
    func cancelWhilePreparing() async throws {
        listener.hold(.prepare)
        let starting = Task { try await start(with: listener) }
        try await waitUntil { listener.isWaiting(at: .prepare) }

        await dictation.cancel()
        listener.release(.prepare)
        try await starting.value

        #expect(!listener.microphoneOpen)
        #expect(dictation.phase == .idle)
        #expect(dictation.transcript.isEmpty)
    }

    @Test("app left while the microphone is being prepared: it never opens, not even on return")
    func backgroundWhilePreparing() async throws {
        listener.hold(.prepare)
        let starting = Task { try await start(with: listener) }
        try await waitUntil { listener.isWaiting(at: .prepare) }

        let outcome = await dictation.enterBackground()
        listener.release(.prepare)
        try await starting.value

        #expect(outcome == .abandoned)
        #expect(!listener.microphoneOpen)
        #expect(dictation.phase == .idle)
    }

    @Test("app left while dictating: the microphone closes and what was heard is kept")
    func backgroundWhileRecording() async throws {
        try await start(with: listener)

        #expect(await dictation.enterBackground() == .finished("Fix the invoices export"))
        #expect(!listener.microphoneOpen)
    }

    @Test("a dictation started right after a Cancel keeps listening when the cancelled one ends its preparation")
    func restartAfterCancel() async throws {
        let cancelled = FakeSpeechListener(heard: "Cancelled words")
        cancelled.hold(.prepare)
        let starting = Task { try await start(with: cancelled) }
        try await waitUntil { cancelled.isWaiting(at: .prepare) }
        await dictation.cancel()

        try await start(with: listener)
        cancelled.release(.prepare)
        try await starting.value

        #expect(!cancelled.microphoneOpen)
        #expect(listener.microphoneOpen)
        #expect(await dictation.stop() == "Fix the invoices export")
    }

    @Test("Cancel while the transcript is being finished: nothing is kept")
    func cancelWhileFinishing() async throws {
        try await start(with: listener)
        listener.hold(.finish)
        let stopping = Task { () -> String? in await dictation.stop() }
        try await waitUntil { listener.isWaiting(at: .finish) }

        await dictation.cancel()
        listener.release(.finish)

        #expect(await stopping.value == nil)
        #expect(dictation.phase == .idle)
        #expect(dictation.transcript.isEmpty)
    }

    @Test("microphone cut by iOS: the dictation asks to be finished and keeps what was heard")
    func microphoneCut() async throws {
        try await start(with: listener)
        #expect(!dictation.interrupted)

        listener.interrupt()

        #expect(dictation.interrupted)
        #expect(await dictation.stop() == "Fix the invoices export")
        #expect(!listener.microphoneOpen)
    }

    @Test("transcription failing while listening: the dictation asks to be finished and keeps what was heard")
    func transcriptionFailure() async throws {
        try await start(with: listener)
        try await waitUntil { !dictation.transcript.isEmpty }

        listener.failTranscription()

        try await waitUntil { dictation.interrupted }
        #expect(await dictation.stop() == "Fix the invoices export")
    }

    @Test("transcription failing before any word: the failure is known, not taken for silence")
    func transcriptionFailureBeforeAnyWord() async throws {
        let silent = FakeSpeechListener(heard: "")
        try await start(with: silent)

        silent.failTranscription()

        try await waitUntil { dictation.interrupted }
        #expect(await dictation.stop()?.isEmpty == true)
        #expect(dictation.failure != nil)
    }
}
