internal import CasePathsCore
internal import CoreServices.AE
public import Errors
internal import Files
public import Foundation
internal import Logging
internal import OrderedCollections
package import Processes

// --- [SERVICES] ------------------------------------------------------------------------

public actor DictionaryCache {
    public struct Descriptor: Sendable {
        public let url: URL
        public let identifier: String
        public let build: String?
        public let executableName: String?
        public let scriptingDefinitionFile: String?
        public let isDynamic: Bool

        public init(
            url: URL,
            identifier: String,
            build: String? = nil,
            executableName: String? = nil,
            scriptingDefinitionFile: String? = nil,
            isDynamic: Bool = false,
        ) {
            self.url = url
            self.identifier = identifier
            self.build = build
            self.executableName = executableName
            self.scriptingDefinitionFile = scriptingDefinitionFile
            self.isDynamic = isDynamic
        }
    }

    private enum Source {
        case running(pid_t)
        case sdef(URL)
        case bundle(URL)
    }

    private struct StaticEntry {
        let modified: Date?
        let dictionary: ScriptingDictionary
    }

    private static let logger = Logger(label: String(reflecting: DictionaryCache.self))
    private static let cacheLimit = 64

    private var staticFiles: OrderedDictionary<URL, StaticEntry> = [:]
    private var bundles: OrderedDictionary<URL, (build: String?, processes: Set<ProcessInstance>, reading: Task<Result<ScriptingDictionary, DomainError<AppleEventReason>>, Never>)> = [:]

    public init() {}

    public func dictionary(at file: URL) throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let key = file.standardizedFileURL
        let modified = try Self.modificationDate(of: key)
        if let hit = staticFiles[key], hit.modified == modified, modified != nil {
            touch(&staticFiles, key: key, value: hit)
            return hit.dictionary
        }
        let data = try Self.readData(at: key)
        let parsed = try ScriptingDictionary(definition: data)
        touch(&staticFiles, key: key, value: StaticEntry(modified: modified, dictionary: parsed))
        return parsed
    }

    package func dictionary(
        for descriptor: Descriptor,
        running processes: Set<ProcessInstance> = [],
        fallbackDefinition: URL? = nil,
    ) async throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let key = descriptor.url.standardizedFileURL
        let reading =
            switch bundles[key] {
                case .some(let hit) where hit.build == descriptor.build && hit.processes == processes: hit.reading
                case .some, .none:
                    Task {
                        await Result { () async throws(DomainError<AppleEventReason>) in
                            let live = processes.filter { process in !process.hasExited }.max { first, second in (first.started, first.pid) < (second.started, second.pid) }?.pid
                            return try await Self.load(descriptor, running: live, fallbackDefinition: fallbackDefinition)
                        }
                    }
            }
        touch(&bundles, key: key, value: (descriptor.build, processes, reading))
        let read = await reading.value
        if read.is(\.failure), bundles[key]?.reading == reading { bundles[key] = nil }
        return try read.get()
    }

    private func touch<Value>(_ cache: inout OrderedDictionary<URL, Value>, key: URL, value: Value) {
        cache.removeValue(forKey: key)
        if cache.count >= Self.cacheLimit { cache.removeFirst() }
        cache[key] = value
    }

    private static func modificationDate(of url: URL) throws(DomainError<AppleEventReason>) -> Date? {
        do {
            return try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        } catch {
            throw DomainError<AppleEventReason>(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    private static func readData(at url: URL) throws(DomainError<AppleEventReason>) -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw DomainError<AppleEventReason>(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    private static func readOptionalData(at url: URL) throws(DomainError<AppleEventReason>) -> Data? {
        do {
            return try url.ifPresent { try Data(contentsOf: url) }
        } catch {
            throw DomainError<AppleEventReason>(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    private static func load(_ descriptor: Descriptor, running pid: pid_t?, fallbackDefinition: URL?) async throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let bundle = Bundle(url: descriptor.url)
        let cache = Bundle.main.bundleIdentifier.flatMap { server in
            descriptor.build.map { build in URL.cachesDirectory.appending(components: server, descriptor.identifier, "\(build).sdef") }
        }
        let statics: [Source?] = [
            descriptor.scriptingDefinitionFile.flatMap { name in bundle?.url(forResource: name, withExtension: URL(filePath: name).pathExtension.isEmpty ? "sdef" : nil) }.map(Source.sdef),
            descriptor.executableName.flatMap { name in bundle?.url(forResource: name, withExtension: "sdef") }.map(Source.sdef),
            bundle.map { installed in Source.bundle(installed.bundleURL) },
        ]
        let live: [Source?] = [pid.map(Source.running), cache.map(Source.sdef), fallbackDefinition.map(Source.sdef)]
        let sources = (descriptor.isDynamic ? live + statics : statics + live).compactMap(\.self)
        return try await readFirst(from: sources, fallback: DomainError<AppleEventReason>(subject: descriptor.url.path(percentEncoded: false), reason: .undeclared), cache: cache)
    }

    private static func readFirst(
        from sources: [Source],
        fallback: DomainError<AppleEventReason>,
        cache: URL?,
    ) async throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        var priorFailure: DomainError<AppleEventReason>?
        for source in sources {
            let read: Result<(dictionary: ScriptingDictionary, raw: Data?)?, DomainError<AppleEventReason>> = await Result {
                () async throws(DomainError<AppleEventReason>) -> (dictionary: ScriptingDictionary, raw: Data?)? in
                switch source {
                    case .running(let process):
                        let data = try await ScriptingDictionary.definition(of: NSAppleEventDescriptor(processIdentifier: process))
                        return (try ScriptingDictionary(definition: data), data)
                    case .sdef(let file):
                        let data = try readOptionalData(at: file)
                        return try data.map { data throws(DomainError<AppleEventReason>) in (try ScriptingDictionary(definition: data), nil) }
                    case .bundle(let bundle):
                        let data = try await ScriptingDictionary.definition(terminology: bundle)
                        return (try ScriptingDictionary(definition: data), nil)
                }
            }
            switch (read, cache) {
                case (.success(nil), _):
                    continue
                case (.success(.some((let dictionary, let raw?))), .some(let cache)):
                    do {
                        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try raw.write(to: cache, options: .atomic)
                    } catch {
                        logger.error("cache write failed", error: DomainError<AppleEventReason>(subject: cache.path(percentEncoded: false), reason: .foundation(error as NSError)))
                    }
                    return dictionary
                case (.success(.some((let dictionary, _))), _):
                    return dictionary
                case (.failure(let failure), _) where failure.reason.is(\.cancelled):
                    throw failure
                case (.failure(let failure), _) where failure.reason == .osa(AppleEventStatus(OSStatus(resNotFound))):
                    continue
                case (.failure(let failure), _):
                    priorFailure = priorFailure ?? failure
            }
        }
        throw priorFailure ?? fallback
    }
}
