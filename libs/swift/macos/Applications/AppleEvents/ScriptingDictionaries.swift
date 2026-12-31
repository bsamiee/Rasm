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

public final class ScriptingDictionaries: Sendable {
    private enum Source: Hashable, Sendable {
        case file(URL, Stat)
        case fallback(URL, modified: Duration)
        case running(ProcessInstance)
        case terminology

        var isCurrent: Bool {
            switch self {
            case .file(let url, let version): (try? url.status()?.contentVersion) == version
            case .fallback(let url, let modified): (try? url.status().map { Duration($0.st_mtim) }) == modified
            case .running, .terminology: true
            }
        }
    }

    private struct Key: Hashable, Sendable {
        let installation: Installation
        let source: Source
    }

    private struct Request: Hashable, Sendable {
        let key: Key
        let revision: UInt64?
        let prompting: Bool
        let allowsPrompt: Bool
        let deadline: ContinuousClock.Instant?
    }

    private enum Destination: Hashable, Sendable {
        case source(Key)
        case file(URL)
    }

    private struct Parses: Sendable {
        var kept: BoundedCache<Key, ScriptingDictionary>
        var revision: UInt64 = 0
        var refreshing: [Destination: UInt64] = [:]

        mutating func begin(_ key: Key, at destination: Destination, observed: UInt64?) -> (id: UInt64, dropped: ScriptingDictionary?) {
            switch observed {
            case let observed?: return (observed, nil)
            case nil:
                revision += 1
                refreshing[destination] = revision
                return (revision, kept.removeValue(forKey: key))
            }
        }

        func owns(_ destination: Destination, id: UInt64, refresh: Bool) -> Bool { refresh ? refreshing[destination] == id : revision == id && refreshing[destination] == nil }

        mutating func finish(_ destination: Destination, id: UInt64, refresh: Bool) -> Bool {
            let owned = owns(destination, id: id, refresh: refresh)
            let retiring = refresh && owned
            refreshing[destination] = retiring ? nil : refreshing[destination]
            revision += retiring ? 1 : 0
            return owned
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

    private func cutoff(_ deadline: ContinuousClock.Instant?) -> ContinuousClock.Instant? { [deadline, discovery.replyDeadline.map { ContinuousClock.now.advanced(by: $0) }].compactMap(\.self).min() }

    // --- [DICTIONARIES]

    @concurrent public func dictionary(of installation: Installation, by deadline: ContinuousClock.Instant? = nil) async throws(ApplicationError) -> ScriptingDictionary {
        let limit = cutoff(deadline)
        return try await dictionary(for: DefinitionSources(of: installation, cacheDirectory: discovery.cacheDirectory, by: limit), by: limit)
    }

    @concurrent public func dictionary(
        of application: RunningApplication, in installation: Installation? = nil, refreshing: Bool = false, prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> ScriptingDictionary {
        let limit = cutoff(deadline)
        try ApplicationError.checkDeadline(limit)
        let selected = try await blocking { () throws(ApplicationError) in
            try application.requireLive()
            let selected = if let installation { installation } else { try application.installation }
            try ApplicationError.require(selected.runs(application.application), .absent)
            return selected
        }
        let sources = DefinitionSources(of: selected, receiver: application, cacheDirectory: discovery.cacheDirectory, by: limit)
        let dictionary = try await dictionary(for: sources, refreshing: refreshing, prompting: prompting, by: limit)
        try await blocking { () throws(ApplicationError) in
            try application.requireLive()
            try ApplicationError.require(selected.runs(application.application), .absent)
        }
        try ApplicationError.checkDeadline(limit)
        return dictionary
    }

    func dictionary(for sources: DefinitionSources, refreshing: Bool = false, prompting: Bool = false, by deadline: ContinuousClock.Instant?) async throws(ApplicationError) -> ScriptingDictionary {
        try ApplicationError.checkDeadline(deadline)
        let installation = sources.installation
        let isDynamic = installation.scriptingDefinitionIsDynamic
        let known = installation.canReuse(after: [])
        let reusable = known && !isDynamic
        @Sendable func read(
            _ source: Source, prompts: Bool = false, cache: URL? = nil, _ define: @escaping @Sendable (UInt64) async throws(ApplicationError) -> ScriptingDictionary?
        ) async throws(ApplicationError) -> ScriptingDictionary? {
            try ApplicationError.checkDeadline(deadline)
            let key = Key(installation: installation, source: source)
            let destination = cache.map(Destination.file) ?? .source(key)
            let (held, revision) = parses.withLock { parses in (refreshing || !reusable ? nil : parses.kept[key], refreshing ? nil : parses.revision) }
            @Sendable func current(_ dictionary: ScriptingDictionary?) async throws(ApplicationError) -> ScriptingDictionary? {
                let fresh = try await dictionary != nil && reusable ? blocking { () throws(ApplicationError) in installation.isCurrent && source.isCurrent } : false
                try ApplicationError.checkDeadline(deadline)
                return fresh ? dictionary : nil
            }
            @Sendable func load() async throws(ApplicationError) -> ScriptingDictionary? {
                let (start, dropped) = parses.withLock { $0.begin(key, at: destination, observed: revision) }
                var retained: ScriptingDictionary?
                defer {
                    let displaced = parses.withLock { parses in parses.finish(destination, id: start, refresh: refreshing) ? retained.map { parses.kept.insert($0, forKey: key).displaced } : nil }
                    extendLifetime((dropped, displaced))
                }
                var dictionary = try await define(start)
                dictionary?.isDynamic = isDynamic
                retained = try await current(dictionary)
                return dictionary
            }
            let request = Request(key: key, revision: revision, prompting: prompts, allowsPrompt: prompting, deadline: deadline)
            return switch try await current(held) {
            case let held?: held
            case _ where !known || (refreshing && isDynamic): try await load()
            default: try await readings.value(for: request, load)
            }
        }
        @Sendable func file(_ url: URL, as source: @Sendable (Stat) -> Source) async throws(ApplicationError) -> ScriptingDictionary? {
            try ApplicationError.checkDeadline(deadline)
            return switch try await blocking({ () throws(ApplicationError) in try ApplicationError.catching(url.status(), as: ApplicationError.file)?.contentVersion }) {
            case let version?: try await read(source(version)) { _ async throws(ApplicationError) in try await blocking { () throws(ApplicationError) in try ScriptingDictionary(contentsOf: url) } }
            case nil: nil
            }
        }
        let receiver = Deferred<(@Sendable (Bool) async throws(ApplicationError) -> ScriptingDictionary?)?, Never>()
        @Sendable func live() async throws(ApplicationError) -> ScriptingDictionary? {
            try ApplicationError.checkDeadline(deadline)
            let receivers = try await sources.running()
            let candidates = receivers.count > 1 ? receivers.map { $0.process.rawValue }.sorted() : []
            try ApplicationError.require(candidates.isEmpty, .unmatched(SearchError(subject: "running process", reason: .ambiguous, query: installation.identifier, candidates: candidates)))
            let reply: (@Sendable (Bool) async throws(ApplicationError) -> ScriptingDictionary?)? = receivers.first.map { process, definition in
                { @Sendable prompts async throws(ApplicationError) in
                    try await read(.running(process), prompts: prompts, cache: sources.cache) { [self] start async throws(ApplicationError) in
                        let bytes = try await definition(prompts)
                        let dictionary = try await blocking { () throws(ApplicationError) in try ScriptingDictionary(definition: bytes) }
                        try await store(bytes, at: sources.cache, for: installation, readAt: start, refresh: refreshing, by: deadline)
                        return dictionary
                    }
                }
            }
            receiver.resolve(reply)
            return try await reply?(false)
        }
        @Sendable func disk() async throws(ApplicationError) -> ScriptingDictionary? {
            switch sources.cache {
            case let cache? where !isDynamic || !refreshing && receiver.isResolved: try await file(cache) { version in .file(cache, version) }
            default: nil
            }
        }
        let definitions = try await blocking { () throws(ApplicationError) in installation.definitionFiles }
        let declared: [@Sendable () async throws(ApplicationError) -> ScriptingDictionary?] = definitions.map { url in
            { () async throws(ApplicationError) in try await file(url) { version in .file(url, version) } }
        }
        let terminology = { @Sendable () async throws(ApplicationError) -> ScriptingDictionary? in
            try await read(.terminology) { _ async throws(ApplicationError) in
                let bytes = try await sources.terminology()
                return try await blocking { () throws(ApplicationError) in try bytes.map(ScriptingDictionary.init(definition:)) }
            }
        }
        let sequence: [@Sendable () async throws(ApplicationError) -> ScriptingDictionary?] = isDynamic ? [live, disk] + declared : declared + [terminology, live, disk]
        return try await NSAppleEventDescriptor.withDeadline(deadline) { [discovery] () async throws(ApplicationError) in
            do throws(ApplicationError) { return try await Self.first(of: sequence[...], targetingInstance: sources.targetsInstance) } catch
                where error != .cancelled && error != .deadlineExpired && !(sources.targetsInstance && error == .notRunning)
            {
                let failure = error
                try ApplicationError.checkDeadline(deadline)
                let files = try await blocking { () throws(ApplicationError) in discovery.fallbackDefinition(installation) }
                let fallbacks: [@Sendable () async throws(ApplicationError) -> ScriptingDictionary?] = files.map { url in
                    { () async throws(ApplicationError) in try await file(url) { version in .fallback(url, modified: Duration(version.st_mtim)) } }
                }
                do throws(ApplicationError) { return try await Self.first(of: fallbacks[...]) } catch where error != .cancelled && error != .deadlineExpired {
                    try ApplicationError.checkDeadline(deadline)
                    let retry = prompting && failure.requiresConsent ? receiver.result?.get() : nil
                    let prompted = try await retry?(true)
                    let combined = error == .undeclared ? failure : failure == .undeclared ? error : failure.adding([error])
                    return try ApplicationError.require(prompted, or: combined)
                }
            }
        }
    }

    private func store(_ bytes: Data, at cache: URL?, for installation: Installation, readAt start: UInt64, refresh: Bool, by deadline: ContinuousClock.Instant?) async throws(ApplicationError) {
        switch cache {
        case let cache?:
            try await writes.withLock(for: cache) { () async throws(ApplicationError) in
                try await blocking { () throws(ApplicationError) in
                    let current = installation.isCurrent && parses.withLock { $0.owns(.file(cache), id: start, refresh: refresh) }
                    try ApplicationError.checkDeadline(deadline)
                    do throws(FileError) { try (current ? cache : nil)?.writeAtomically(bytes, durability: .atomic) } catch {
                        Logger(label: String(reflecting: ScriptingDictionary.Discovery.self)).error("cache write failed", error: error)
                    }
                }
            }
        case nil: ()
        }
    }

    private static func first(
        of readings: ArraySlice<@Sendable () async throws(ApplicationError) -> ScriptingDictionary?>, targetingInstance: Bool = false, refused: ApplicationError? = nil
    ) async throws(ApplicationError) -> ScriptingDictionary {
        let read = try ApplicationError.require(readings.first, or: refused ?? .undeclared)
        switch await Result(catching: read) {
        case .success(let dictionary?): return dictionary
        case .success(nil): return try await first(of: readings.dropFirst(), targetingInstance: targetingInstance, refused: refused)
        case .failure(let failure) where failure == .cancelled || failure == .deadlineExpired || targetingInstance && failure == .notRunning: throw failure
        case .failure(let failure):
            let replaces = refused.map { $0.is(\.unmatched) || failure.requiresConsent && !$0.requiresConsent } ?? true
            return try await first(of: readings.dropFirst(), targetingInstance: targetingInstance, refused: replaces ? failure : refused)
        }
    }

    // --- [COMMANDS]

    public func command(
        _ query: ScriptingDictionary.Command.Query, taking arguments: Set<String> = [], of application: RunningApplication, prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, command: ScriptingDictionary.Command) {
        let limit = cutoff(deadline)
        return try await Self.command(query, taking: arguments) { refreshing throws(ApplicationError) in try await dictionary(of: application, refreshing: refreshing, prompting: prompting, by: limit)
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

extension ScriptingDictionary {
    @MemberwiseInit(.public) public struct Discovery: Sendable {
        public static let applicationCaches: URL? = Bundle.main.bundleIdentifier.map { identifier in URL.cachesDirectory.appending(component: identifier, directoryHint: .isDirectory) }

        public var cacheDirectory: URL? = Self.applicationCaches
        public var replyDeadline: Duration? = nil
        public var replyDepthLimit: Int? = nil
        public var fallbackDefinition: @Sendable (Installation) -> [URL] = { _ in [] }
    }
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
            var replies: [AppleEventValue] = []
            try await requests.indices.async.forEach { index async throws(ApplicationError) in
                try ApplicationError.checkDeadline(deadline)
                let request = requests[index]
                let keys = Set(request.arguments.keys)
                let (dictionary, command): (ScriptingDictionary, ScriptingDictionary.Command) =
                    switch standard {
                    case let standard?: (standard, try standard.command(request.query, taking: keys))
                    case nil: try await dictionaries.command(request.query, taking: keys, of: application, by: deadline)
                    }
                let reply = try await dictionaries.send(command, request.arguments, using: dictionary, to: application, by: deadline)
                await delivered(request.documents)
                replies.append(reply)
            }
            try ApplicationError.require(replies.count == requests.count, .cancelled)
            return replies.count == 1 ? replies[0] : .list(replies)
        }
    }
}

struct DefinitionSources: Sendable {
    let installation: Installation
    let cache: URL?
    var targetsInstance = false
    let running: @Sendable () async throws(ApplicationError) -> [(process: ProcessInstance, definition: @Sendable (_ prompting: Bool) async throws(ApplicationError) -> Data)]
    let terminology: @Sendable () async throws(ApplicationError) -> Data?
}

extension DefinitionSources {
    init(of installation: Installation, receiver: RunningApplication? = nil, cacheDirectory: URL?, by deadline: ContinuousClock.Instant?) {
        let directory = receiver != nil && installation.scriptingDefinitionIsDynamic ? nil : cacheDirectory
        self.init(
            installation: installation,
            cache: directory.flatMap { directory in installation.build.map { build in directory.appending(component: Self.fingerprint(installation.url, build)).appendingPathExtension("sdef") } },
            targetsInstance: receiver != nil,
            running: { () async throws(ApplicationError) in
                let receivers = if let receiver { [receiver] } else { try await installation.runningInstances }
                return receivers.map { application in
                    (application.process, { prompting async throws(ApplicationError) in try await ScriptingDictionary.definition(of: application, by: deadline, prompting: prompting) })
                }
            }, terminology: { () async throws(ApplicationError) in try await ScriptingDictionary.definition(terminology: installation.url) })
    }

    private static func fingerprint(_ bundle: URL, _ build: String) -> String { SHA256.hash(bytes: "\(bundle.absoluteString)\n\(build)".utf8Span.span.bytes).hexEncodedString() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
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

extension ApplicationError { fileprivate var requiresConsent: Bool { self[case: \.notPermitted]?.code == OSStatus(errAEEventWouldRequireUserConsent) } }
