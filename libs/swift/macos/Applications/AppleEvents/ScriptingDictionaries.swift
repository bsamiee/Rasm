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
internal import Privacy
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
            case .fallback(let url, let modified): (try? url.status()?.modified) == modified
            case .running, .terminology: true
            }
        }
    }

    private enum Key: Hashable, Sendable {
        case definition(Installation, Source)
        case cache(URL)
        case request(Installation, Source, refreshing: Bool, prompting: Bool?, by: ContinuousClock.Instant?)
    }

    private struct Readers: Sendable {
        let tasks = SharedTasks<Key, ScriptingDictionary?, ApplicationError>()
        let refresh: Key?
        var count = 0

        func writer(at url: URL, ownedBy owner: Self?, current: Bool) -> (@Sendable (Data) throws(FileError) -> Void)? {
            switch owner {
            case let writer? where current && tasks === writer.tasks: { bytes throws(FileError) in try url.writeAtomically(bytes, durability: .atomic) }
            case nil, .some: nil
            }
        }

        mutating func withdraw(_ reader: Self) -> Bool {
            count -= tasks === reader.tasks ? 1 : 0
            return count == 0
        }
    }

    public static let shared = ScriptingDictionaries()

    private let discovery: ScriptingDictionary.Discovery
    private let parses: Mutex<(kept: BoundedCache<Key, ScriptingDictionary>, active: [Key: Readers])>
    private let writes = AsyncLock(keyedBy: URL.self)

    public init(_ discovery: ScriptingDictionary.Discovery = .init(), capacity: Int = 64) {
        self.discovery = discovery
        parses = Mutex((BoundedCache(capacity: capacity), [:]))
    }

    private func cutoff(_ deadline: ContinuousClock.Instant?) -> ContinuousClock.Instant? { [deadline, discovery.replyDeadline.map { ContinuousClock.now.advanced(by: $0) }].compacted().min() }

    // --- [DICTIONARIES] ----------------------------------------------------------------

    @concurrent public func dictionary(of installation: Installation, refreshing: Bool = false, by deadline: ContinuousClock.Instant? = nil) async throws(ApplicationError) -> ScriptingDictionary {
        let limit = cutoff(deadline)
        try ApplicationError.checkDeadline(limit)
        return try await dictionary(for: DefinitionSources(of: installation, cacheDirectory: discovery.cacheDirectory, by: limit), refreshing: refreshing, by: limit)
    }

    @concurrent public func dictionary(
        of application: RunningApplication, in installation: Installation? = nil, refreshing: Bool = false, prompting: Bool = false, by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> ScriptingDictionary {
        let limit = cutoff(deadline)
        let selected = try await blocking(by: limit) { () throws(ApplicationError) in
            try application.requireLive()
            let selected = if let installation { installation } else { try application.installation }
            try ApplicationError.require(selected.runs(application.application), .absent)
            return selected
        }
        let sources = DefinitionSources(of: selected, receiver: application, cacheDirectory: discovery.cacheDirectory, by: limit)
        let dictionary = try await dictionary(for: sources, refreshing: refreshing, prompting: prompting, by: limit)
        try await blocking(by: limit) { () throws(ApplicationError) in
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
        let shareable = known && !(refreshing && isDynamic)
        let localDeadline = shareable ? nil : deadline
        let cache = isDynamic && sources.targetsInstance ? nil : sources.cache

        let store = cache.map { url in
            { @Sendable [self] (bytes: Data, owner: Readers?) async throws(ApplicationError) in
                try await writes.withLock(for: url) { () async throws(ApplicationError) in
                    try await blocking(by: deadline) { () throws(ApplicationError) in
                        let current = owner != nil && installation.isCurrent
                        let write = parses.withLock { state in state.active[.cache(url)]?.writer(at: url, ownedBy: owner, current: current) }
                        try ApplicationError.checkDeadline(deadline)
                        do throws(FileError) { try write?(bytes) } catch { Logger(label: String(reflecting: ScriptingDictionary.Discovery.self)).error("cache write failed", error: error) }
                    }
                }
            }
        }

        @Sendable func read(
            _ source: Source, prompts: Bool = false, _ define: @escaping @Sendable (Readers?) async throws(ApplicationError) -> ScriptingDictionary?
        ) async throws(ApplicationError) -> ScriptingDictionary? {
            let key = Key.definition(installation, source)
            let (destination, consent, limit): (Key, Bool?, ContinuousClock.Instant?) =
                switch source {
                case .running: (cache.map(Key.cache) ?? key, prompting ? prompts : nil, deadline)
                case .file, .fallback, .terminology: (key, nil, localDeadline)
                }
            let request = Key.request(installation, source, refreshing: refreshing, prompting: consent, by: limit)
            try ApplicationError.checkDeadline(deadline)
            let (readers, owner, removed) = parses.withLock { state in
                let active = state.active[destination]
                let join = !refreshing || shareable && active?.refresh == request
                var group = (join ? active : nil) ?? Readers(refresh: refreshing ? request : nil)
                let owns = refreshing || group.refresh == nil
                group.count += owns ? 1 : 0
                state.active[destination] = group
                return (group, owns ? group : nil, join ? nil : state.kept.removeEntry(forKey: key))
            }
            extendLifetime(removed)
            defer {
                let retired = owner.flatMap { reader in parses.withLock { state in state.active[destination]?.withdraw(reader) == true ? state.active.removeValue(forKey: destination) : nil } }
                extendLifetime(retired)
            }
            @Sendable func current() async throws(ApplicationError) -> Bool { try await blocking(by: limit) { () throws(ApplicationError) in source.isCurrent && installation.isCurrent } }
            @Sendable func parse() async throws(ApplicationError) -> ScriptingDictionary? {
                let lookup = reusable && !refreshing && parses.withLock { $0.kept.peek(key) != nil }
                let hit = try await lookup ? current() : false
                try ApplicationError.checkDeadline(limit)
                switch hit ? parses.withLock({ $0.kept[key] }) : nil {
                case let dictionary?: return dictionary
                case nil:
                    var dictionary = try await define(owner)
                    dictionary?.isDynamic = isDynamic
                    let keep = reusable && dictionary != nil && owner != nil
                    let fresh = try await keep ? current() : false
                    try ApplicationError.checkDeadline(limit)
                    let displaced = (fresh ? dictionary : nil).flatMap { value in
                        parses.withLock { state in state.active[destination]?.tasks === readers.tasks ? state.kept.insert(value, forKey: key).displaced : nil }
                    }
                    extendLifetime(displaced)
                    return dictionary
                }
            }
            return try await shareable ? readers.tasks.value(for: request, parse) : parse()
        }
        @Sendable func file(_ url: URL, fallback: Bool = false) async throws(ApplicationError) -> ScriptingDictionary? {
            let status = try await blocking(by: deadline) { () throws(ApplicationError) in try ApplicationError.catching(url.status(), as: ApplicationError.file) }
            return switch status {
            case nil: nil
            case let status?:
                try await read(fallback && !isDynamic ? .fallback(url, modified: status.modified) : .file(url, status.contentVersion)) { _ async throws(ApplicationError) in
                    try await blocking(by: localDeadline) { () throws(ApplicationError) in try ScriptingDictionary(contentsOf: url) }
                }
            }
        }
        @Sendable func files(fallback: Bool) async throws(ApplicationError) -> ScriptingDictionary? {
            let urls = try await blocking(by: deadline) { [discovery] () throws(ApplicationError) in fallback ? discovery.fallbackDefinition(installation) : installation.definitionFiles }
            return try await Self.first(of: urls) { url async throws(ApplicationError) in try await file(url, fallback: fallback) }
        }
        @Sendable func terminology() async throws(ApplicationError) -> ScriptingDictionary? {
            try await read(.terminology) { _ async throws(ApplicationError) in
                switch try await sources.terminology() {
                case let bytes?: try await blocking(by: localDeadline) { () throws(ApplicationError) in try ScriptingDictionary(definition: bytes) }
                case nil: nil
                }
            }
        }
        return try await NSAppleEventDescriptor.withDeadline(deadline) { () async throws(ApplicationError) in
            var receiver: (reply: (@Sendable (Bool) async throws(ApplicationError) -> ScriptingDictionary?)?, disk: URL?) = (nil, isDynamic ? nil : cache)
            func live() async throws(ApplicationError) -> ScriptingDictionary? {
                try ApplicationError.checkDeadline(deadline)
                let receivers = try await sources.running()
                try ApplicationError.require(
                    receivers.count <= 1,
                    .unmatched(SearchError(subject: "running process", reason: .ambiguous, query: installation.identifier, candidates: receivers.map { $0.process.rawValue }.sorted())))
                let reply = receivers.first.map { process, definition in
                    { @Sendable (prompts: Bool) async throws(ApplicationError) in
                        try await read(.running(process), prompts: prompts) { owner async throws(ApplicationError) in
                            let bytes = try await definition(prompts)
                            let dictionary = try await blocking(by: deadline) { () throws(ApplicationError) in try ScriptingDictionary(definition: bytes) }
                            try await store?(bytes, owner)
                            return dictionary
                        }
                    }
                }
                receiver = (reply, isDynamic && refreshing ? nil : cache)
                return try await reply?(false)
            }
            func disk() async throws(ApplicationError) -> ScriptingDictionary? { if let url = receiver.disk { try await file(url) } else { nil } }
            func declared() async throws(ApplicationError) -> ScriptingDictionary? { try await files(fallback: false) }
            let sequence: [() async throws(ApplicationError) -> ScriptingDictionary?] = isDynamic ? [live, disk, declared] : [declared, terminology, live, disk]
            do throws(ApplicationError) {
                return try await ApplicationError.require(
                    Self.first(of: sequence, targetingInstance: sources.targetsInstance) { read async throws(ApplicationError) in try await read() }, or: .undeclared)
            } catch let failure where !failure.endsDiscovery(targetingInstance: sources.targetsInstance) {
                do throws(ApplicationError) { return try await ApplicationError.require(files(fallback: true), or: .undeclared) } catch where !error.endsDiscovery(targetingInstance: false) {
                    try ApplicationError.checkDeadline(deadline)
                    let prompted = try await prompting && failure.requiresConsent ? receiver.reply?(true) : nil
                    let combined = error == .undeclared ? failure : failure == .undeclared ? error : failure.adding([error])
                    return try ApplicationError.require(prompted, or: combined)
                }
            }
        }
    }

    private static func first<Input>(
        of inputs: [Input], targetingInstance: Bool = false, _ read: @escaping @Sendable (Input) async throws(ApplicationError) -> ScriptingDictionary?
    ) async throws(ApplicationError) -> ScriptingDictionary? {
        let initial: Result<ScriptingDictionary?, ApplicationError> = .success(nil)
        let last = inputs.indices.last
        let attempts = inputs.indexed().async.reductions((done: false, result: initial)) { previous, entry in
            let attempt = await Result { () async throws(ApplicationError) in try await read(entry.element) }
            switch attempt {
            case .success(nil): return (entry.index == last, previous.result)
            case .failure(let error) where !error.endsDiscovery(targetingInstance: targetingInstance):
                let replaces = previous.result.failure.map { $0.is(\.unmatched) || error.requiresConsent && !$0.requiresConsent } ?? true
                return (entry.index == last, replaces ? attempt : previous.result)
            default: return (true, attempt)
            }
        }
        var matches = attempts.filter(\.done).makeAsyncIterator()
        let selected = await matches.next(isolation: #isolation)
        try ApplicationError.require(inputs.isEmpty || selected != nil, .cancelled)
        return try selected?.result.get()
    }

    // --- [COMMANDS] ---------------------------------------------------------------------

    @concurrent public func command(
        _ query: ScriptingDictionary.Command.Query, taking arguments: Set<String> = [], of application: RunningApplication, in installation: Installation? = nil, prompting: Bool = false,
        by deadline: ContinuousClock.Instant? = nil
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, command: ScriptingDictionary.Command) {
        let limit = cutoff(deadline)
        let resolved = try await Self.command(query, taking: arguments) { refresh async throws(ApplicationError) in
            try await dictionary(of: application, in: installation, refreshing: refresh, prompting: prompting, by: limit)
        }
        try ApplicationError.checkDeadline(limit)
        return resolved
    }

    static func command(
        _ query: ScriptingDictionary.Command.Query, taking arguments: Set<String>, in dictionary: (_ refreshing: Bool) async throws(ApplicationError) -> ScriptingDictionary
    ) async throws(ApplicationError) -> (dictionary: ScriptingDictionary, command: ScriptingDictionary.Command) {
        let initial = await Result { () async throws(ApplicationError) in try await dictionary(false) }
        let known = try initial.failure == .undeclared ? ScriptingDictionary.undeclared : initial.get()
        do throws(ApplicationError) { return (known, try known.command(query, taking: arguments)) } catch .unmatched(let miss) where known.isDynamic && miss.reason == .missing {
            let current = try await dictionary(true)
            return (current, try current.command(query, taking: arguments))
        }
    }

    @discardableResult public func send(
        _ command: ScriptingDictionary.Command, _ arguments: [String: AppleEventValue] = [:], using dictionary: ScriptingDictionary, to application: RunningApplication,
        by deadline: ContinuousClock.Instant? = nil, activation: ScriptingDictionary.Activation = .preserveForeground
    ) async throws(ApplicationError) -> AppleEventValue {
        let value = { @Sendable [depth = discovery.replyDepthLimit] (object: NSAppleEventDescriptor) in AppleEventValue(object, in: dictionary, remainingDepth: depth) }
        return try await NSAppleEventDescriptor.send(
            making: { pid throws(ApplicationError) in try dictionary.event(command, arguments, to: pid, activation: activation) }, to: application, by: deadline,
            formatOffending: { object in
                let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
                do { return String(validating: try encoder.encode(value(object)), as: UTF8.self) } catch { return error.localizedDescription }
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
        private static let open = ScriptingDictionary.Command.Query.event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenDocuments))
        private let requests: [(documents: [URL], command: ScriptingDictionary.Command?, arguments: [String: AppleEventValue])]

        package init(_ documents: [URL], with parameters: [String: AppleEventValue]) throws(ApplicationError) {
            let standard = ScriptingDictionary.undeclared
            switch documents.first {
            case nil:
                try ApplicationError.require(parameters.isEmpty, .unsupportedOpenParameters)
                requests = [([], try standard.command(.event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEReopenApplication))), [:])]
            case .some:
                let files = try standard.command(Self.open)
                let direct = try ApplicationError.require(files.parameters.first(where: \.isDirect), or: .invalidDefinition)
                try ApplicationError.require(
                    parameters.isEmpty || documents.allSatisfy(\.isFileURL) && !parameters.keys.contains { $0 == direct.name || AEKeyword(codeString: $0) == direct.code }, .unsupportedOpenParameters)
                lazy var address = Result { () throws(ApplicationError) in try standard.command(.event(class: AEEventClass(kAEInternetSuite), id: AEEventID(kAEISGetURL))) }
                requests = try documents.lazy.chunked { previous, next in previous.isFileURL && next.isFileURL }.map { items throws(ApplicationError) in
                    let first = items[items.startIndex]
                    return try first.isFileURL
                        ? (Array(items), parameters.isEmpty ? files : nil, parameters.merging([direct.name: .list(items.map(AppleEventValue.file))]) { _, value in value })
                        : ([first], address.get(), [direct.name: .text(first.absoluteString)])
                }
            }
        }

        package func send(
            to application: RunningApplication, by deadline: ContinuousClock.Instant?, dictionaries: ScriptingDictionaries, delivered: @escaping @Sendable ([URL]) async -> Void = { _ in }
        ) async throws(ApplicationError) -> AppleEventValue {
            let sends = requests.async.map { request in
                try ApplicationError.checkDeadline(deadline)
                let (dictionary, command): (ScriptingDictionary, ScriptingDictionary.Command) =
                    switch request.command {
                    case let command?: (.undeclared, command)
                    case nil: try await dictionaries.command(Self.open, taking: Set(request.arguments.keys), of: application, by: deadline)
                    }
                let reply = try await dictionaries.send(command, request.arguments, using: dictionary, to: application, by: deadline)
                await delivered(request.documents)
                return reply
            }
            let replies = try await ApplicationError.catching { try await Array(sends) }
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
        self.init(
            installation: installation,
            cache: cacheDirectory.flatMap { directory in installation.build.map { build in directory.appending(component: Self.fingerprint(installation.url, build)).appendingPathExtension("sdef") } },
            targetsInstance: receiver != nil,
            running: { () async throws(ApplicationError) in
                let receivers = if let receiver { [receiver] } else { try await installation.runningInstances(by: deadline) }
                return receivers.map { application in
                    (application.process, { prompting async throws(ApplicationError) in try await ScriptingDictionary.definition(of: application, by: deadline, prompting: prompting) })
                }
            }, terminology: { () async throws(ApplicationError) in try await ScriptingDictionary.definition(terminology: installation.url, by: installation.canReuse(after: []) ? nil : deadline) })
    }

    private static func fingerprint(_ bundle: URL, _ build: String) -> String { SHA256.hash(bytes: "\(bundle.absoluteString)\n\(build)".utf8Span.span.bytes).hexEncodedString() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    @discardableResult public func open(
        _ documents: [URL], with parameters: [String: AppleEventValue] = [:], within limit: Duration? = nil, dictionaries: ScriptingDictionaries = .shared
    ) async throws(ApplicationError) -> AppleEventValue {
        let deadline = limit.map { ContinuousClock.now.advanced(by: $0) }
        return try await OpenRequest(documents, with: parameters).send(to: self, by: deadline, dictionaries: dictionaries)
    }

    @discardableResult public func send(
        _ query: ScriptingDictionary.Command.Query, _ arguments: [String: AppleEventValue] = [:], within limit: Duration? = nil, activation: ScriptingDictionary.Activation = .preserveForeground,
        dictionaries: ScriptingDictionaries = .shared
    ) async throws(ApplicationError) -> AppleEventValue {
        let deadline = limit.map { ContinuousClock.now.advanced(by: $0) }
        let (dictionary, command) = try await dictionaries.command(query, taking: Set(arguments.keys), of: self, by: deadline)
        return try await dictionaries.send(command, arguments, using: dictionary, to: self, by: deadline, activation: activation)
    }
}

extension ApplicationError {
    fileprivate var requiresConsent: Bool { self[case: \.notPermitted]?.automationRefusal == .notDetermined }
    fileprivate func endsDiscovery(targetingInstance: Bool) -> Bool { self == .cancelled || self == .deadlineExpired || targetingInstance && self == .notRunning }
}
