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
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension ScriptingDictionary {
    public struct Discovery: Sendable {
        public static let applicationCaches: URL? = Bundle.main.bundleIdentifier.map { identifier in URL.cachesDirectory.appending(component: identifier, directoryHint: .isDirectory) }

        public var cacheDirectory: URL?
        public var replyDeadline: Duration?
        public var fallbackDefinition: @Sendable (Installation) -> URL?

        public init(cacheDirectory: URL? = Self.applicationCaches, replyDeadline: Duration? = nil, fallbackDefinition: @escaping @Sendable (Installation) -> URL? = { _ in nil }) {
            (self.cacheDirectory, self.replyDeadline, self.fallbackDefinition) = (cacheDirectory, replyDeadline, fallbackDefinition)
        }
    }
}

private struct DefinitionSources: Hashable, Sendable {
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

    init(of installation: Installation, running: ProcessInstance?, _ discovery: ScriptingDictionary.Discovery) throws(ApplicationError) {
        let bundle = Bundle(url: installation.url)
        self.installation = installation
        resources = [
            installation.scriptingDefinitionFile.flatMap { name in bundle?.url(forResource: name, withExtension: URL(filePath: name).pathExtension.isEmpty ? "sdef" : nil) },
            installation.executableName.flatMap { name in bundle?.url(forResource: name, withExtension: "sdef") }
        ].compactMap(\.self)
        cache = discovery.cacheDirectory.flatMap { directory in
            installation.build.map { build in
                let fingerprint = SHA256.hash(bytes: "\(installation.url.absoluteString)\n\(build)".utf8Span.span.bytes)
                return directory.appending(component: fingerprint.hexEncodedString()).appendingPathExtension("sdef")
            }
        }
        fallback = discovery.fallbackDefinition(installation)
        modified = try (resources + [cache, fallback].compactMap(\.self)).map { file throws(ApplicationError) -> Duration? in
            try ApplicationError.catching { try file.ifPresent { try Duration(file.filePath.stat().st_mtim) } }
        }
        self.running = running
        deadline = discovery.replyDeadline
    }

    func read() async throws(ApplicationError) -> ScriptingDictionary {
        let declared = [Source.bundle(installation.url)] + resources.map(Source.file)
        let live = [running.map { process in Source.running(process, within: deadline, cache: cache) }, cache.map(Source.file), fallback.map(Source.file)].compactMap(\.self)
        let sources = installation.scriptingDefinitionIsDynamic ? live + declared : declared + live
        var dictionary = try await Self.read(sources[...])
        dictionary.isDynamic = installation.scriptingDefinitionIsDynamic
        return dictionary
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

public final class ScriptingDictionaries: Sendable {
    private enum Key: Hashable, Sendable {
        case installation(DefinitionSources)
        case process(ProcessInstance)
    }

    public static let shared = ScriptingDictionaries()

    private let discovery: ScriptingDictionary.Discovery
    private let kept: Mutex<BoundedCache<Key, ScriptingDictionary>>
    private let readings = SharedTasks<Key, ScriptingDictionary, ApplicationError>()

    public init(_ discovery: ScriptingDictionary.Discovery = .init(), capacity: Int = 64) {
        self.discovery = discovery
        kept = Mutex(BoundedCache(capacity: capacity))
    }

    // --- [DICTIONARIES]

    @concurrent public func dictionary(of installation: Installation) async throws(ApplicationError) -> ScriptingDictionary {
        let newest = try installation.runningInstances.map(\.process).max { first, second in (first.started, first.pid) < (second.started, second.pid) }
        let sources = try DefinitionSources(of: installation, running: newest, discovery)
        return installation.scriptingDefinitionIsDynamic
            ? try await readings.value(for: .installation(sources)) { () async throws(ApplicationError) in try await sources.read() } : try await dictionary(for: .installation(sources), sources.read)
    }

    @concurrent public func dictionary(of application: RunningApplication, refreshing: Bool = false) async throws(ApplicationError) -> ScriptingDictionary {
        try await dictionary(for: .process(application.process), refreshing: refreshing) { [discovery] () async throws(ApplicationError) in
            try await DefinitionSources(of: application.installation, running: application.process, discovery).read()
        }
    }

    private func dictionary(
        for key: Key, refreshing: Bool = false, _ read: @escaping @Sendable () async throws(ApplicationError) -> ScriptingDictionary
    ) async throws(ApplicationError) -> ScriptingDictionary {
        switch refreshing ? nil : kept.withLock({ held in held[key] }) {
        case let known?: return known
        case nil:
            let dictionary = try await readings.value(for: key, read)
            kept.withLock { held in held[key] = dictionary }
            return dictionary
        }
    }

    // --- [COMMANDS]

    public func command(
        _ query: ScriptingDictionary.Command.Query, taking arguments: Set<String> = [], of application: RunningApplication
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, command: ScriptingDictionary.Command) {
        try await Self.command(query, taking: arguments) { refreshing throws(ApplicationError) in try await self.dictionary(of: application, refreshing: refreshing) }
    }

    static func command(
        _ query: ScriptingDictionary.Command.Query, taking arguments: Set<String>, in dictionary: (_ refreshing: Bool) async throws(ApplicationError) -> ScriptingDictionary
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, command: ScriptingDictionary.Command) {
        let known =
            switch await Result(catching: { () async throws(ApplicationError) in try await dictionary(false) }) {
            case .success(let declared): declared
            case .failure(.undeclared): try ScriptingDictionary.undeclared.get()
            case .failure(let failure): throw failure
            }
        switch Result(catching: { () throws(ApplicationError) in try known.command(query, taking: arguments) }) {
        case .success(let command): return (known, command)
        case .failure where known.isDynamic:
            let current = try await dictionary(true)
            return (current, try current.command(query, taking: arguments))
        case .failure(let failure): throw failure
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    @discardableResult public func send(
        _ query: ScriptingDictionary.Command.Query, _ arguments: [String: AppleEventValue] = [:], within limit: Duration? = nil, activation: ScriptingDictionary.Activation = .preserveForeground,
        dictionaries: ScriptingDictionaries = .shared
    ) async throws(ApplicationError) -> AppleEventValue {
        let deadline = limit.map { limit in ContinuousClock.now.advanced(by: limit) }
        let (dictionary, command) = try await dictionaries.command(query, taking: Set(arguments.keys), of: self)
        return try await dictionary.send(command, arguments, to: process.pid, by: deadline, activation: activation)
    }
}
