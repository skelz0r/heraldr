import Foundation

struct HerdrDispatchVersion: Equatable, Sendable {
    let version: [Int]
    let protocolNumber: Int?

    init(version: [Int], protocolNumber: Int?) {
        self.version = version
        self.protocolNumber = protocolNumber
    }

    init?(versionOutput: String) {
        var version: [Int]?
        var protocolNumber: Int?
        for line in versionOutput.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 2 else { continue }
            switch fields[0] {
            case "herdr-dispatch":
                let parts = fields[1].split(separator: ".").map { Int($0) }
                guard parts.count == 3, !parts.contains(nil) else { return nil }
                version = parts.compactMap(\.self)
            case "protocol":
                protocolNumber = Int(fields[1])
            default:
                continue
            }
        }
        guard let version else { return nil }
        self.init(version: version, protocolNumber: protocolNumber)
    }

    func canStandIn(for bundled: HerdrDispatchVersion) -> Bool {
        protocolNumber != nil && protocolNumber == bundled.protocolNumber && version.lexicographicallyPrecedes(bundled.version) == false
    }
}

struct QueueScript: Equatable, Sendable {
    static let copyPath = "\"$HOME/.local/state/heraldr/herdr-dispatch\""

    let path: String
    let isCopy: Bool

    var invocation: String { "/bin/bash \(path)" }

    static let copy = QueueScript(path: copyPath, isCopy: true)

    static func onMac(at path: String) -> QueueScript {
        QueueScript(path: ShellWord.quoted(path), isCopy: false)
    }

    static func choose(macPath: String?, macVersion: HerdrDispatchVersion?, bundled: HerdrDispatchVersion) -> QueueScript {
        guard let macPath, macPath.hasPrefix("/"), let macVersion, macVersion.canStandIn(for: bundled) else { return .copy }
        return .onMac(at: macPath)
    }

    static let bundledCopy: Data = Bundle.main.resource("herdr-dispatch")

    static let bundledVersion: HerdrDispatchVersion = {
        guard let version = HerdrDispatchVersion(versionOutput: String(decoding: Bundle.main.resource("herdr-dispatch.version"), as: UTF8.self))
        else { fatalError("unreadable herdr-dispatch.version in the bundle") }
        return version
    }()
}

enum ShellWord {
    static func quoted(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

extension Bundle {
    func resource(_ name: String) -> Data {
        guard let url = url(forResource: name, withExtension: nil), let data = try? Data(contentsOf: url) else {
            fatalError("\(name) missing from the bundle")
        }
        return data
    }
}

actor QueueResolver {
    private var resolution: Task<QueueScript, any Error>?
    private var resolved: QueueScript?

    func script(using dispatcher: Dispatcher) async throws -> QueueScript {
        if let resolution { return try await resolution.value }
        let resolving = Task { try await dispatcher.resolveQueueScript() }
        resolution = resolving
        do {
            let script = try await resolving.value
            if resolution == resolving { resolved = script }
            return script
        } catch {
            forget(resolving)
            throw error
        }
    }

    func forget(_ script: QueueScript) {
        guard resolved == script else { return }
        resolution = nil
        resolved = nil
    }

    private func forget(_ failed: Task<QueueScript, any Error>) {
        if resolution == failed { resolution = nil }
    }
}
