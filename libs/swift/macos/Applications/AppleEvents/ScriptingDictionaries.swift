internal import Algorithms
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

struct DefinitionSources: Sendable {
    let installation: Installation
    let cache: URL?
    let running: @Sendable () async throws(ApplicationError) -> [(process: ProcessInstance, definition: @Sendable (_ prompting: Bool) async throws(ApplicationError) -> Data)]
    let terminology: @Sendable () async throws(ApplicationError) -> Data?
}

extension DefinitionSources {
    init(of installation: Installation, receiver: RunningApplication? = nil, cacheDirectory: URL?, by deadline: ContinuousClock.Instant?) {
        let directory = receiver != nil && installation.scriptingDefinitionIsDynamic ? nil : cacheDirectory
        self.init(
            installation: installation,
            cache: directory.flatMap { directory in installation.build.map { build in directory.appending(component: Self.fingerprint(installation.url, build)).appendingPathExtension("sdef") } },
            running: { () async throws(ApplicationError) in
                let receivers = if let receiver { [receiver] } else { try await installation.runningInstances }
                return receivers.map { application in
                    (application.process, { prompting async throws(ApplicationError) in try await ScriptingDictionary.definition(of: application, by: deadline, prompting: prompting) })
                }
            }, terminology: { () async throws(ApplicationError) in try await ScriptingDictionary.definition(terminology: installation.url) })
    }

    private static func fingerprint(_ bundle: URL, _ build: String) -> String { SHA256.hash(bytes: "\(bundle.absoluteString)\n\(build)".utf8Span.span.bytes).hexEncodedString() }
}

public final class ScriptingDictionaries: Sendable {
    private enum Source: Hashable, Sendable {
        case file(URL, Stat)
        case fallback(URL, modified: Duration)
        case running(ProcessInstance)
        case terminology
    }

    private struct Key: Hashable, Sendable {
        let installation: Installation
        let source: Source
    }

    private struct Request: Hashable, Sendable {
        let key: Key
        let revision: UInt64?
        let prompting: Bool
        let deadline: ContinuousClock.Instant?
    }

    private struct Parses: Sendable {
        var kept: BoundedCache<Key, ScriptingDictionary>
        private(set) var revision: UInt64 = 0

        mutating func refresh(_ key: Key) -> (revision: UInt64, dropped: ScriptingDictionary?) {
            revision += 1
            return (revision, kept.removeValue(forKey: key))
        }

        mutating func publish(_ dictionary: ScriptingDictionary, for key: Key, readAt start: UInt64, refreshing: Bool) -> [(key: Key, value: ScriptingDictionary)] {
            let displaced = revision == start ? kept.insert(dictionary, forKey: key).displaced : []
            revision += refreshing ? 1 : 0
            return displaced
        }
    }

    public static let shared = ScriptingDictionaries()

    private let discovery: ScriptingDictionary.Discovery
    private let parses: Mutex<Parses>
    private let writes = AsyncLock(keyedBy: URL.self)
    private let readings = SharedTasks<Request, ScriptingDictionary?, ApplicationError>()

    public init(_ discovery: ScriptingDictionary.Discovery = .init(), capacity: Int = 64) {
        self.discovery = discovery
        parses = Mutex(Parses(kept: BoundedCache(capacity: capacity)))
    }

    // --- [DICTIONARIES]

    private func cutoff(_ deadline: ContinuousClock.Instant?) -> ContinuousClock.Instant? { [deadline, discovery.replyDeadline.map { ContinuousClock.now.advanced(by: $0) }].compactMap(\.self).min() }

    @concurrent public func dictionary(of installation: Installation, by deadline: ContinuousClock.Instant? = nil) async throws(ApplicationError) -> ScriptingDictionary {
        let limit = cutoff(deadline)
        return try await dictionary(for: DefinitionSources(of: installation, cacheDirectory: discovery.cacheDirectory, by: limit), by: limit)
    }

    @concurrent public func dictionary(
        of application: RunningApplication, in installation: Installation? = nil, refreshing: Bool = false, prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> ScriptingDictionary {
        let limit = cutoff(deadline)
        let selected = try await blocking { () throws(ApplicationError) in
            try application.requireLive()
            let selected = if let installation { installation } else { try application.installation }
            try ApplicationError.require(selected.runs(application.application), .absent)
            return selected
        }
        let sources = DefinitionSources(of: selected, receiver: application, cacheDirectory: discovery.cacheDirectory, by: limit)
        let dictionary = try await dictionary(for: sources, refreshing: refreshing, prompting: prompting, by: limit)
        try application.requireLive()
        return dictionary
    }

    func dictionary(for sources: DefinitionSources, refreshing: Bool = false, prompting: Bool = false, by deadline: ContinuousClock.Instant?) async throws(ApplicationError) -> ScriptingDictionary {
        let installation = sources.installation
        let isDynamic = installation.scriptingDefinitionIsDynamic
        @Sendable func read(
            _ source: Source, prompts: Bool = false, _ define: @escaping @Sendable (_ start: UInt64) async throws(ApplicationError) -> ScriptingDictionary?
        ) async throws(ApplicationError) -> ScriptingDictionary? {
            try ApplicationError.checkDeadline(deadline)
            let key = Key(installation: installation, source: source)
            let (held, revision) = parses.withLock { parses in (refreshing || isDynamic ? nil : parses.kept[key], parses.revision) }
            switch held {
            case .some: return held
            case nil:
                let request = Request(key: key, revision: refreshing ? nil : revision, prompting: prompts, deadline: deadline)
                return try await readings.value(for: request) { [self] () async throws(ApplicationError) in
                    let (start, dropped) = refreshing ? parses.withLock { $0.refresh(key) } : (revision, nil)
                    var dictionary = try await define(start)
                    dictionary?.isDynamic = isDynamic
                    let displaced = isDynamic ? nil : dictionary.map { dictionary in parses.withLock { $0.publish(dictionary, for: key, readAt: start, refreshing: refreshing) } }
                    extendLifetime((dropped, displaced))
                    return dictionary
                }
            }
        }
        @Sendable func file(_ url: URL, as source: @Sendable (Stat) -> Source) async throws(ApplicationError) -> ScriptingDictionary? {
            switch try await blocking({ () throws(ApplicationError) in try ApplicationError.catching(url.status(), as: ApplicationError.file)?.contentVersion }) {
            case let version?:
                try await read(source(version)) { _ async throws(ApplicationError) in try await blocking { () throws(ApplicationError) in try ScriptingDictionary(contentsOf: url) } }
            case nil: nil
            }
        }
        @Sendable func reply(prompts: Bool) async throws(ApplicationError) -> ScriptingDictionary? {
            let receivers = try await sources.running()
            let candidates = receivers.count > 1 ? receivers.map { $0.process.rawValue }.sorted() : []
            try ApplicationError.require(candidates.isEmpty, .unmatched(SearchError(subject: "running process", reason: .ambiguous, query: installation.identifier, candidates: candidates)))
            return switch receivers.first {
            case let (process, definition)?:
                try await read(.running(process), prompts: prompts) { [self] start async throws(ApplicationError) in
                    let bytes = try await definition(prompts)
                    let dictionary = try await blocking { () throws(ApplicationError) in try ScriptingDictionary(definition: bytes) }
                    try await store(bytes, at: sources.cache, readAt: start)
                    return dictionary
                }
            case nil: nil
            }
        }
        @Sendable func disk() async throws(ApplicationError) -> ScriptingDictionary? {
            let isAmbiguous = try await isDynamic ? sources.running().count > 1 : false
            return switch sources.cache {
            case let cache? where !isAmbiguous: try await file(cache) { version in .file(cache, version) }
            default: nil
            }
        }
        let live: [@Sendable () async throws(ApplicationError) -> ScriptingDictionary?] = [{ () async throws(ApplicationError) in try await reply(prompts: false) }, disk]
        let declared: [@Sendable () async throws(ApplicationError) -> ScriptingDictionary?] = installation.definitionFiles.map { url in
            { () async throws(ApplicationError) in try await file(url) { version in .file(url, version) } }
        }
        let terminology = { @Sendable () async throws(ApplicationError) -> ScriptingDictionary? in
            try await read(.terminology) { _ async throws(ApplicationError) in try await sources.terminology().map(ScriptingDictionary.init(definition:)) }
        }
        let fallbacks: [@Sendable () async throws(ApplicationError) -> ScriptingDictionary?] = discovery.fallbackDefinition(installation).map { url in
            { () async throws(ApplicationError) in try await file(url) { version in .fallback(url, modified: Duration(version.st_mtim)) } }
        }
        let sequence = isDynamic ? live + declared : declared + [terminology] + live
        return try await NSAppleEventDescriptor.withDeadline(deadline) { () async throws(ApplicationError) in
            do throws(ApplicationError) { return try await Self.first(of: sequence[...]) } catch
                where error != .cancelled && error != .deadlineExpired
            {
                let failure = error
                do throws(ApplicationError) { return try await Self.first(of: fallbacks[...]) } catch where error != .cancelled && error != .deadlineExpired {
                    let prompted = try await prompting && failure.requiresConsent ? reply(prompts: true) : nil
                    let combined = error == .undeclared ? failure : failure == .undeclared ? error : failure.adding([error])
                    return try ApplicationError.require(prompted, or: combined)
                }
            }
        }
    }

    private func store(_ bytes: Data, at cache: URL?, readAt start: UInt64) async throws(ApplicationError) {
        switch cache {
        case let cache?:
            try await writes.withLock(for: cache) { () async throws(ApplicationError) in
                try await blocking { () throws(ApplicationError) in
                    do throws(FileError) {
                        switch parses.withLock({ parses in parses.revision }) {
                        case start: try cache.writeAtomically(bytes, durability: .atomic)
                        default: ()
                        }
                    } catch { Logger(label: String(reflecting: ScriptingDictionary.Discovery.self)).error("cache write failed", error: error) }
                }
            }
        case nil: ()
        }
    }

    private static func first(
        of readings: ArraySlice<@Sendable () async throws(ApplicationError) -> ScriptingDictionary?>, refused: ApplicationError? = nil
    ) async throws(ApplicationError) -> ScriptingDictionary {
        let read = try ApplicationError.require(readings.first, or: refused ?? .undeclared)
        switch await Result(catching: read) {
        case .success(let dictionary?): return dictionary
        case .success(nil): return try await first(of: readings.dropFirst(), refused: refused)
        case .failure(let failure) where failure == .cancelled || failure == .deadlineExpired: throw failure
        case .failure(let failure):
            let replaces = refused.map { $0.is(\.unmatched) || failure.requiresConsent && !$0.requiresConsent } ?? true
            return try await first(of: readings.dropFirst(), refused: replaces ? failure : refused)
        }
    }

    // --- [COMMANDS]

    public func command(
        _ query: ScriptingDictionary.Command.Query, taking arguments: Set<String> = [], of application: RunningApplication, prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, command: ScriptingDictionary.Command) {
        let limit = cutoff(deadline)
        return try await Self.command(query, taking: arguments) { refreshing throws(ApplicationError) in
            try await dictionary(of: application, refreshing: refreshing, prompting: prompting, by: limit)
        }
    }

    static func command(
        _ query: ScriptingDictionary.Command.Query, taking arguments: Set<String>, in dictionary: (_ refreshing: Bool) async throws(ApplicationError) -> ScriptingDictionary
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, command: ScriptingDictionary.Command) {
        let known =
            switch await Result(catching: { () async throws(ApplicationError) in try await dictionary(false) }) {
            case .failure(.undeclared): ScriptingDictionary.undeclared
            case let result: try result.get()
            }
        do throws(ApplicationError) { return (known, try known.command(query, taking: arguments)) } catch .unmatched(let miss) where known.isDynamic && miss.reason == .missing {
            let current = try await dictionary(true)
            return (current, try current.command(query, taking: arguments))
        }
    }

    package func send(
        _ command: ScriptingDictionary.Command, _ arguments: [String: AppleEventValue], using dictionary: ScriptingDictionary, to application: RunningApplication,
        by deadline: ContinuousClock.Instant?, activation: ScriptingDictionary.Activation = .preserveForeground
    ) async throws(ApplicationError) -> AppleEventValue {
        let value = { @Sendable [depth = discovery.replyDepthLimit] (object: NSAppleEventDescriptor) in AppleEventValue(object, in: dictionary, remainingDepth: depth) }
        return try await NSAppleEventDescriptor.send(
            making: { pid throws(ApplicationError) in try dictionary.event(command, arguments, to: pid, activation: activation) }, to: application, by: deadline,
            formatOffending: { object in
                switch Result(catching: { try JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601).encode(value(object)) }) {
                case .success(let data): String(validating: data, as: UTF8.self)
                case .failure(let error): error.localizedDescription
                }
            }, reading: value)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationError {
    fileprivate var requiresConsent: Bool { self[case: \.notPermitted]?.code == OSStatus(errAEEventWouldRequireUserConsent) }
}

extension RunningApplication {
    package struct OpenRequest: Sendable {
        private let requests: [(documents: [URL], query: ScriptingDictionary.Command.Query, arguments: [String: AppleEventValue])]
        private let standard: ScriptingDictionary?

        package init(_ documents: [URL], with parameters: [String: AppleEventValue]) throws(ApplicationError) {
            let namesDirect = parameters.keys.contains { $0 == "direct" || AEKeyword(codeString: $0) == AEKeyword(keyDirectObject) }
            let takesParameters = !documents.isEmpty && documents.allSatisfy(\.isFileURL) && !namesDirect
            try ApplicationError.require(parameters.isEmpty || takesParameters, .unsupportedOpenParameters)
            standard = parameters.isEmpty ? ScriptingDictionary.undeclared : nil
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
            let replies = try await requests.concurrentMap(maxConcurrent: 1) { [standard] request async throws(ApplicationError) in
                let keys = Set(request.arguments.keys)
                let (dictionary, command) =
                    if let standard { (standard, try standard.command(request.query, taking: keys)) } else {
                        try await dictionaries.command(request.query, taking: keys, of: application, by: deadline)
                    }
                let reply = try await dictionaries.send(command, request.arguments, using: dictionary, to: application, by: deadline)
                await delivered(request.documents)
                return reply
            }
            return replies.count == 1 ? replies[0] : .list(replies)
        }
    }

    @discardableResult public func open(
        _ documents: [URL], with parameters: [String: AppleEventValue] = [:], within limit: Duration? = nil, dictionaries: ScriptingDictionaries = .shared
    ) async throws(ApplicationError) -> AppleEventValue {
        let deadline = limit.map { limit in ContinuousClock.now.advanced(by: limit) }
        return try await OpenRequest(documents, with: parameters).send(to: self, by: deadline, dictionaries: dictionaries)
    }

    @discardableResult public func send(
        _ query: ScriptingDictionary.Command.Query, _ arguments: [String: AppleEventValue] = [:], within limit: Duration? = nil, activation: ScriptingDictionary.Activation = .preserveForeground,
        dictionaries: ScriptingDictionaries = .shared
    ) async throws(ApplicationError) -> AppleEventValue {
        let deadline = limit.map { limit in ContinuousClock.now.advanced(by: limit) }
        let (dictionary, command) = try await dictionaries.command(query, taking: Set(arguments.keys), of: self, by: deadline)
        return try await dictionaries.send(command, arguments, using: dictionary, to: self, by: deadline, activation: activation)
    }
}
