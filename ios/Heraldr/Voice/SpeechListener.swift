import Foundation

struct HeardText: Equatable, Sendable {
    let text: String
    let isFinal: Bool

    init(_ text: String, isFinal: Bool) {
        self.text = text
        self.isFinal = isFinal
    }
}

enum ListeningEvent: Sendable {
    case level(Float)
    case interrupted
}

@MainActor
protocol SpeechListener: AnyObject {
    func prepare(locale: Locale, vocabulary: [String]) async throws
    func listen(onEvent: @escaping @MainActor @Sendable (ListeningEvent) -> Void) throws -> AsyncThrowingStream<HeardText, any Error>
    func stopMicrophone()
    func finish() async
    func cancel() async
}
