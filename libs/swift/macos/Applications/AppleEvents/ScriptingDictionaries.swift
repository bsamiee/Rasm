internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreServices.AE
internal import CryptoKit
internal import Encoding
internal import Files
public import Foundation
internal import Logging
internal import MemberwiseInit
internal import Processes
internal import Search
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension ScriptingDictionary {
    @MemberwiseInit(.public) public struct Discovery: Sendable {
        public static let applicationCaches: URL? = Bundle.main.bundleIdentifier.map { identifier in URL.cachesDirectory.appending(component: identifier, directoryHint: .isDirectory) }

        public var cacheDirectory: URL? = Self.applicationCaches
        public var replyDeadline: Duration? = nil
        public var replyDepthLimit: Int? = nil
        public var fallbackDefinition: @Sendable (Installation) -> [URL] = { _ in [] }
    }
}

private struct DefinitionSources: Hashable, Sendable {
    private enum Source {
        case running(RunningApplication, cache: URL?)
        case file(URL)
        case bundle(URL)

        func read(by deadline: ContinuousClock.Instant?, prompting: Bool = false) async throws(ApplicationError) -> ScriptingDictionary? {
            try ApplicationError.checkCancellation()
            switch self {
            case .running(let application, _) where !application.isAlive: return nil
            case .running(let application, let cache):
                let data = try await ScriptingDictionary.definition(of: application, by: deadline, prompting: prompting)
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
    private let modified: [Duration?]
    private let running: RunningApplication?

    init(of installation: Installation, running: RunningApplication?, cacheDirectory: URL?) {
        let bundle = Bundle(url: installation.url)
        self.installation = installation
        resources = Array(
            [
                installation.scriptingDefinitionFile.flatMap { name in bundle?.url(forResource: name, withExtension: URL(filePath: name).pathExtension.isEmpty ? "sdef" : nil) },
                installation.executableName.flatMap { name in bundle?.url(forResource: name, withExtension: "sdef") }
            ].compactMap(\.self).uniqued())
        cache = cacheDirectory.flatMap { directory in
            installation.build.map { build in
                let fingerprint = SHA256.hash(bytes: "\(installation.url.absoluteString)\n\(build)".utf8Span.span.bytes)
                return directory.appending(component: fingerprint.hexEncodedString()).appendingPathExtension("sdef")
            }
        }
        modified = (resources + [cache].compactMap(\.self)).map(Self.modification)
        self.running = running
    }

    static func modification(_ file: URL) -> Duration? { try? Duration(file.filePath.stat().st_mtim) }

    func read(
        by deadline: ContinuousClock.Instant?, prompting: Bool, fallback: () async throws(ApplicationError) -> ScriptingDictionary?
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, primary: Bool) {
        let receiver = running.map { Source.running($0, cache: cache) }
        let declared = [Source.bundle(installation.url)] + resources.map(Source.file)
        let live = [receiver, cache.map(Source.file)].compactMap(\.self)
        let sources = installation.scriptingDefinitionIsDynamic ? live + declared : declared + live
        let (found, primary): (ScriptingDictionary, Bool) =
            switch await Result(catching: { () async throws(ApplicationError) in try await Self.read(sources[...], by: deadline) }) {
            case .success(let dictionary): (dictionary, true)
            case .failure(.cancelled): throw .cancelled
            case .failure(.deadlineExpired): throw .deadlineExpired
            case .failure(let failure): try await Self.recover(failure, with: fallback, prompting: prompting ? receiver : nil, by: deadline)
            }
        var dictionary = found
        dictionary.isDynamic = installation.scriptingDefinitionIsDynamic
        return (dictionary, primary)
    }

    private static func recover(
        _ failure: ApplicationError, with fallback: () async throws(ApplicationError) -> ScriptingDictionary?, prompting receiver: Source?, by deadline: ContinuousClock.Instant?
    ) async throws(ApplicationError) -> (ScriptingDictionary, Bool) {
        let alternative = await Result(catching: fallback)
        return switch (alternative, failure, receiver) {
        case (.success(let dictionary?), _, _): (dictionary, false)
        case (.failure(.cancelled), _, _): throw .cancelled
        case (.failure(.deadlineExpired), _, _): throw .deadlineExpired
        case (_, .notPermitted(let status), let receiver?) where status.code == OSStatus(errAEEventWouldRequireUserConsent):
            switch try await receiver.read(by: deadline, prompting: true) {
            case let dictionary?: (dictionary, true)
            case nil: throw .notRunning
            }
        case (.success(nil), _, _): throw failure
        case (.failure(let fallback), .undeclared, _): throw fallback
        case (.failure(let fallback), _, _): throw ApplicationError([failure, fallback]) ?? failure
        }
    }

    private static func read(_ sources: ArraySlice<Source>, by deadline: ContinuousClock.Instant?, refused: ApplicationError? = nil) async throws(ApplicationError) -> ScriptingDictionary {
        switch sources.first {
        case nil: throw refused ?? ApplicationError.undeclared
        case let source?:
            switch await Result(catching: { () async throws(ApplicationError) in try await source.read(by: deadline) }) {
            case .success(let dictionary?): dictionary
            case .success(nil): try await read(sources.dropFirst(), by: deadline, refused: refused)
            case .failure(.cancelled): throw .cancelled
            case .failure(.deadlineExpired): throw .deadlineExpired
            case .failure(let failure) where failure[case: \.osa] == AppleEventStatus(OSStatus(resNotFound)): try await read(sources.dropFirst(), by: deadline, refused: refused)
            case .failure(.notPermitted(let status)) where status.code == OSStatus(errAEEventWouldRequireUserConsent): try await read(sources.dropFirst(), by: deadline, refused: .notPermitted(status))
            case .failure(let failure): try await read(sources.dropFirst(), by: deadline, refused: refused ?? failure)
            }
        }
    }
}

public final class ScriptingDictionaries: Sendable {
    private enum Key: Hashable, Sendable {
        case installation(DefinitionSources)
        case process(ProcessInstance)
        case file(URL, Duration)
    }

    private struct Request: Hashable, Sendable {
        let key: Key
        var refreshing = false
        var prompting = false
        let deadline: ContinuousClock.Instant?
    }

    public static let shared = ScriptingDictionaries()

    fileprivate let discovery: ScriptingDictionary.Discovery
    private let kept: Mutex<BoundedCache<Key, ScriptingDictionary>>
    private let readings = SharedTasks<Request, ScriptingDictionary, ApplicationError>()

    public init(_ discovery: ScriptingDictionary.Discovery = .init(), capacity: Int = 64) {
        self.discovery = discovery
        kept = Mutex(BoundedCache(capacity: capacity))
    }

    // --- [DICTIONARIES]

    private func cutoff(_ deadline: ContinuousClock.Instant?) -> ContinuousClock.Instant? { [deadline, discovery.replyDeadline.map { ContinuousClock.now.advanced(by: $0) }].compactMap(\.self).min() }

    @concurrent public func dictionary(of installation: Installation, by deadline: ContinuousClock.Instant? = nil) async throws(ApplicationError) -> ScriptingDictionary {
        let deadline = cutoff(deadline)
        return try await NSAppleEventDescriptor.withDeadline(deadline) { [self] () async throws(ApplicationError) in
            let running = try await installation.runningInstances
            let ambiguous = running.count > 1
            let sources = DefinitionSources(
                of: installation, running: ambiguous ? nil : running.first, cacheDirectory: ambiguous && installation.scriptingDefinitionIsDynamic ? nil : discovery.cacheDirectory)
            do throws(ApplicationError) { return try await dictionary(for: Request(key: .installation(sources), deadline: deadline)) { sources } } catch .undeclared where ambiguous {
                throw .unmatched(SearchError(subject: "running process", reason: .ambiguous, query: installation.identifier, candidates: running.map(\.process.rawValue).sorted()))
            }
        }
    }

    @concurrent public func dictionary(
        of application: RunningApplication, in installation: Installation? = nil, refreshing: Bool = false, prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> ScriptingDictionary {
        let limit = cutoff(deadline)
        try application.requireLive()
        let request =
            switch installation {
            case let installed? where !installed.runs(application.application): throw ApplicationError.absent
            default: Request(key: .process(application.process), refreshing: refreshing, prompting: prompting, deadline: limit)
            }
        let dictionary = try await dictionary(for: request) { [discovery] () throws(ApplicationError) in
            let installed =
                switch installation {
                case let known?: known
                case nil: try application.installation
                }
            return DefinitionSources(of: installed, running: application, cacheDirectory: installed.scriptingDefinitionIsDynamic ? nil : discovery.cacheDirectory)
        }
        try application.requireLive()
        return dictionary
    }

    private func dictionary(for request: Request, _ resolve: @escaping @Sendable () throws(ApplicationError) -> DefinitionSources) async throws(ApplicationError) -> ScriptingDictionary {
        try ApplicationError.checkCancellation()
        return try await NSAppleEventDescriptor.withDeadline(request.deadline) { [self] () async throws(ApplicationError) in
            switch cached(request.key, refreshing: request.refreshing) {
            case let known?: return known
            case nil:
                return try await readings.value(for: request) { () async throws(ApplicationError) in
                    let sources = try resolve()
                    let (dictionary, primary) = try await sources.read(by: request.deadline, prompting: request.prompting) { () async throws(ApplicationError) in
                        try await self.fallback(of: sources.installation, refreshing: request.refreshing)
                    }
                    switch primary && !dictionary.isDynamic {
                    case true: self.kept.withLock { held in held[request.key] = dictionary }
                    case false: ()
                    }
                    return dictionary
                }
            }
        }
    }

    private func cached(_ key: Key, refreshing: Bool) -> ScriptingDictionary? {
        kept.withLock { held in
            switch refreshing {
            case true: held.removeValue(forKey: key)
            case false: ()
            }
            return held[key]
        }
    }

    private func fallback(of installation: Installation, refreshing: Bool) async throws(ApplicationError) -> ScriptingDictionary? {
        try await blocking { [self] () throws(ApplicationError) in
            let files = discovery.fallbackDefinition(installation)
            return try readFallback(files[...], caching: !installation.scriptingDefinitionIsDynamic, refreshing: refreshing)
        }
    }

    private func readFallback(_ files: ArraySlice<URL>, caching: Bool, refreshing: Bool, refused: ApplicationError? = nil) throws(ApplicationError) -> ScriptingDictionary? {
        try ApplicationError.checkCancellation()
        switch files.first {
        case nil:
            switch refused {
            case let failure?: throw failure
            case nil: return nil
            }
        case let file?:
            let key = caching ? DefinitionSources.modification(file).map { modified in Key.file(file, modified) } : nil
            switch key.flatMap({ cached($0, refreshing: refreshing) }) {
            case let known?: return known
            case nil: ()
            }
            switch Result(catching: { () throws(ApplicationError) in try ScriptingDictionary(ifPresent: file) }) {
            case .success(let current?):
                _ = key.map { key in kept.withLock { $0[key] = current } }
                return current
            case .success(nil): return try readFallback(files.dropFirst(), caching: caching, refreshing: refreshing, refused: refused)
            case .failure(let failure): return try readFallback(files.dropFirst(), caching: caching, refreshing: refreshing, refused: refused ?? failure)
            }
        }
    }

    // --- [COMMANDS]

    public func command(
        _ query: ScriptingDictionary.Command.Query, taking arguments: Set<String> = [], of application: RunningApplication, prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, command: ScriptingDictionary.Command) {
        try ApplicationError.checkCancellation()
        let deadline = cutoff(deadline)
        return try await NSAppleEventDescriptor.withDeadline(deadline) { () async throws(ApplicationError) in
            try await Self.command(query, taking: arguments) { refreshing throws(ApplicationError) in
                try await self.dictionary(of: application, refreshing: refreshing, prompting: prompting, by: deadline)
            }
        }
    }

    static func command(
        _ query: ScriptingDictionary.Command.Query, taking arguments: Set<String>, in dictionary: (_ refreshing: Bool) async throws(ApplicationError) -> ScriptingDictionary
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, command: ScriptingDictionary.Command) {
        let known =
            switch await Result(catching: { () async throws(ApplicationError) in try await dictionary(false) }) {
            case .failure(.undeclared): try ScriptingDictionary.undeclared.get()
            case let result: try result.get()
            }
        do throws(ApplicationError) { return (known, try known.command(query, taking: arguments)) } catch .unmatched(let miss) where known.isDynamic && miss.reason == .missing {
            let current = try await dictionary(true)
            return (current, try current.command(query, taking: arguments))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    package struct OpenRequest: Sendable {
        private let requests: [(documents: [URL], query: ScriptingDictionary.Command.Query, arguments: [String: AppleEventValue])]
        private let standard: ScriptingDictionary?

        package init(_ documents: [URL], with parameters: [String: AppleEventValue]) throws(ApplicationError) {
            standard =
                switch parameters.isEmpty {
                case true: try ScriptingDictionary.undeclared.get()
                case false
                where !documents.isEmpty && documents.allSatisfy(\.isFileURL) && !parameters.keys.contains(where: { $0 == "direct" || AEKeyword(codeString: $0) == AEKeyword(keyDirectObject) }): nil
                case false: throw .unsupportedOpenParameters
                }
            let open = ScriptingDictionary.Command.Query.event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenDocuments))
            let openURL = ScriptingDictionary.Command.Query.event(class: AEEventClass(kAEInternetSuite), id: AEEventID(kAEISGetURL))
            requests =
                documents.isEmpty
                ? [([], .event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEReopenApplication)), [:])]
                : documents.chunked(on: \.isFileURL).flatMap { files, items in
                    files
                        ? [(Array(items), open, parameters.merging(["direct": .list(items.map(AppleEventValue.file))]) { _, direct in direct })]
                        : items.map { address in ([address], openURL, ["direct": .text(address.absoluteString)]) }
                }
        }

        package func send(
            to application: RunningApplication, by deadline: ContinuousClock.Instant?, dictionaries: ScriptingDictionaries, delivered: @escaping @Sendable ([URL]) async -> Void = { _ in }
        ) async throws(ApplicationError) -> AppleEventValue {
            let replies = try await ApplicationError.catching {
                try await Array(
                    requests.async.map { request -> AppleEventValue in
                        let keys = Set(request.arguments.keys)
                        let (dictionary, command): (ScriptingDictionary, ScriptingDictionary.Command) =
                            switch standard {
                            case let dictionary?: (dictionary, try dictionary.command(request.query, taking: keys))
                            case nil: try await dictionaries.command(request.query, taking: keys, of: application, by: deadline)
                            }
                        let reply = try await dictionary.send(command, request.arguments, to: application, by: deadline, replyDepthLimit: dictionaries.discovery.replyDepthLimit)
                        await delivered(request.documents)
                        return reply
                    })
            }
            return switch replies.count {
            case requests.count: replies.count == 1 ? replies[0] : .list(replies)
            default: throw .cancelled
            }
        }
    }

    @discardableResult public func open(
        _ documents: [URL], with parameters: [String: AppleEventValue] = [:], within limit: Duration? = nil, dictionaries: ScriptingDictionaries = .shared
    ) async throws(ApplicationError) -> AppleEventValue {
        try ApplicationError.checkCancellation()
        let deadline = limit.map { limit in ContinuousClock.now.advanced(by: limit) }
        return try await OpenRequest(documents, with: parameters).send(to: self, by: deadline, dictionaries: dictionaries)
    }

    @discardableResult public func send(
        _ query: ScriptingDictionary.Command.Query, _ arguments: [String: AppleEventValue] = [:], within limit: Duration? = nil, activation: ScriptingDictionary.Activation = .preserveForeground,
        dictionaries: ScriptingDictionaries = .shared
    ) async throws(ApplicationError) -> AppleEventValue {
        let deadline = limit.map { limit in ContinuousClock.now.advanced(by: limit) }
        let (dictionary, command) = try await dictionaries.command(query, taking: Set(arguments.keys), of: self, by: deadline)
        return try await dictionary.send(command, arguments, to: self, by: deadline, activation: activation, replyDepthLimit: dictionaries.discovery.replyDepthLimit)
    }
}
