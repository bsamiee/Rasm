internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreServices.AE
internal import CryptoKit
internal import Encoding
internal import Files
public import Foundation
internal import Logging
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension ScriptingDictionary {
    public struct Discovery: Sendable {
        public var cacheDirectory: URL?
        public var replyDeadline: Duration?
        public var fallbackDefinition: @Sendable (Installation) -> URL?

        public init(cacheDirectory: URL? = nil, replyDeadline: Duration? = nil, fallbackDefinition: @escaping @Sendable (Installation) -> URL? = { _ in nil }) {
            (self.cacheDirectory, self.replyDeadline, self.fallbackDefinition) = (cacheDirectory, replyDeadline, fallbackDefinition)
        }
    }
}

private struct DefinitionSources: Equatable, Sendable {
    private enum Source {
        case running(ProcessInstance, within: Duration?, cache: URL?)
        case file(URL)
        case bundle(URL)

        func read() async throws(ApplicationError) -> ScriptingDictionary? {
            switch self {
            case .running(let process, _, _) where process.hasExited: return nil
            case .running(let process, let deadline, let cache):
                let data = try await ScriptingDictionary.definition(of: NSAppleEventDescriptor(processIdentifier: process.pid), within: deadline)
                let dictionary = try ScriptingDictionary(definition: data)
                do throws(FileError) { try cache?.writeAtomically(data, durability: .atomic) } catch {
                    Logger(label: String(reflecting: ScriptingDictionary.Discovery.self)).error("cache write failed", error: error)
                }
                return dictionary
            case .file(let file): return try ScriptingDictionary(ifPresent: file)
            case .bundle(let bundle): return try await ScriptingDictionary.definition(terminology: bundle).map(ScriptingDictionary.init(definition:))
            }
        }
    }

    let installation: Installation
    private let resources: [URL]
    private let cache: URL?
    private let fallback: URL?
    private let modified: [Duration?]
    private let running: ProcessInstance?
    private let deadline: Duration?

    init(of installation: Installation, _ discovery: ScriptingDictionary.Discovery) throws(ApplicationError) {
        let bundle = Bundle(url: installation.url)
        self.installation = installation
        resources = [
            installation.scriptingDefinitionFile.flatMap { name in bundle?.url(forResource: name, withExtension: URL(filePath: name).pathExtension.isEmpty ? "sdef" : nil) },
            installation.executableName.flatMap { name in bundle?.url(forResource: name, withExtension: "sdef") }
        ].compactMap(\.self)
        cache = discovery.cacheDirectory.flatMap { directory in
            installation.build.map { build in
                let fingerprint = Data((installation.url.absoluteString + "\n" + build).utf8)
                return directory.appending(component: SHA256.hash(data: fingerprint).hexEncodedString()).appendingPathExtension("sdef")
            }
        }
        fallback = discovery.fallbackDefinition(installation)
        modified = try (resources + [cache, fallback].compactMap(\.self)).map { file throws(ApplicationError) -> Duration? in
            try ApplicationError.catching { try file.ifPresent { try Duration(file.filePath.stat().st_mtim) } }
        }
        running = try installation.runningInstances.map(\.process).max { first, second in (first.started, first.pid) < (second.started, second.pid) }
        deadline = discovery.replyDeadline
    }

    func read() async throws(ApplicationError) -> ScriptingDictionary {
        let declared = [Source.bundle(installation.url)] + resources.map(Source.file)
        let live = [running.map { process in Source.running(process, within: deadline, cache: cache) }, cache.map(Source.file), fallback.map(Source.file)].compactMap(\.self)
        let sources = installation.scriptingDefinitionIsDynamic ? live + declared : declared + live
        return try await Self.read(sources[...])
    }

    private static func read(_ sources: ArraySlice<Source>, refused: ApplicationError? = nil) async throws(ApplicationError) -> ScriptingDictionary {
        switch sources.first {
        case nil: throw refused ?? ApplicationError.undeclared
        case let source?:
            switch await Result(catching: source.read) {
            case .success(let dictionary?): dictionary
            case .success(nil): try await read(sources.dropFirst(), refused: refused)
            case .failure(let failure) where failure.is(\.cancelled): throw failure
            case .failure(let failure) where failure[case: \.osa] == AppleEventStatus(OSStatus(resNotFound)): try await read(sources.dropFirst(), refused: refused)
            case .failure(let failure): try await read(sources.dropFirst(), refused: refused ?? failure)
            }
        }
    }
}

package actor DictionaryCache {
    private let discovery: ScriptingDictionary.Discovery
    private var entries: BoundedCache<URL, (sources: DefinitionSources, reading: Task<Result<ScriptingDictionary, ApplicationError>, Never>)>

    package init(_ discovery: ScriptingDictionary.Discovery, capacity: Int) {
        self.discovery = discovery
        entries = BoundedCache(capacity: capacity)
    }

    @concurrent package nonisolated func dictionary(of installation: Installation) async throws(ApplicationError) -> ScriptingDictionary {
        try await dictionary(from: DefinitionSources(of: installation, discovery))
    }

    private func dictionary(from sources: DefinitionSources) async throws(ApplicationError) -> ScriptingDictionary {
        let key = sources.installation.url
        let reading =
            switch entries[key] {
            case let hit? where hit.sources == sources: hit.reading
            case .some, nil: Task.detached { await Result { () async throws(ApplicationError) in try await sources.read() } }
            }
        entries[key] = (sources, reading)
        let outcome = await reading.value
        let keep: Bool =
            switch outcome {
            case .success: !sources.installation.scriptingDefinitionIsDynamic
            case .failure: false
            }
        entries[key] = keep ? entries[key] : entries[key].flatMap { entry in entry.reading == reading ? nil : entry }
        try ApplicationError.checkCancellation()
        return try outcome.get()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    @concurrent public func scriptingDictionary(_ discovery: ScriptingDictionary.Discovery = .init()) async throws(ApplicationError) -> ScriptingDictionary {
        try await DefinitionSources(of: self, discovery).read()
    }
}
