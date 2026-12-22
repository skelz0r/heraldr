#if DEBUG
    import Foundation

    @MainActor
    final class FakeSpeechListener: SpeechListener {
        enum Step: Hashable {
            case prepare
            case finish
        }

        private let heard: String
        private let interruptsItself: Bool
        private(set) var microphoneOpen = false
        private var held: Set<Step> = []
        private var waiting: [Step: CheckedContinuation<Void, Never>] = [:]
        private var onEvent: (@MainActor @Sendable (ListeningEvent) -> Void)?
        private var results: AsyncThrowingStream<HeardText, any Error>.Continuation?

        init(heard: String, interruptsItself: Bool = false) {
            self.heard = heard
            self.interruptsItself = interruptsItself
        }

        func hold(_ step: Step) {
            held.insert(step)
        }

        func release(_ step: Step) {
            held.remove(step)
            waiting.removeValue(forKey: step)?.resume()
        }

        func isWaiting(at step: Step) -> Bool {
            waiting[step] != nil
        }

        func interrupt() {
            onEvent?(.interrupted)
        }

        func failTranscription() {
            results?.finish(throwing: DictationError.noMicrophone)
        }

        func prepare(locale: Locale, vocabulary: [String]) async throws {
            await pass(.prepare)
        }

        func listen(
            onEvent: @escaping @MainActor @Sendable (ListeningEvent) -> Void
        ) throws -> AsyncThrowingStream<HeardText, any Error> {
            let (stream, continuation) = AsyncThrowingStream.makeStream(of: HeardText.self, throwing: (any Error).self)
            self.onEvent = onEvent
            results = continuation
            microphoneOpen = true
            continuation.yield(HeardText(heard, isFinal: false))
            if interruptsItself {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    self?.interrupt()
                }
            }
            return stream
        }

        func stopMicrophone() {
            microphoneOpen = false
        }

        func finish() async {
            await pass(.finish)
            results?.yield(HeardText(heard, isFinal: true))
            results?.finish()
        }

        func cancel() async {
            stopMicrophone()
            results?.finish()
        }

        private func pass(_ step: Step) async {
            guard held.contains(step) else { return }
            await withCheckedContinuation { waiting[step] = $0 }
        }
    }
#endif
