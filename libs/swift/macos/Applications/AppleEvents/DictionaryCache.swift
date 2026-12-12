internal import Caching
internal import CoreServices.AE
internal import CryptoKit
package import Encoding
internal import Files
package import Foundation
internal import Logging
package import Processes

// --- [SERVICES] ------------------------------------------------------------------------

package actor DictionaryCache {
    // --- [SOURCES]

    private enum Source {
        case running(ProcessInstance, within: Duration?, cache: URL?)
        case file(URL)
        case bundle(URL)

        func read() async throws(DomainError<AppleEventReason>) -> ScriptingDictionary? {
            switch self {
            case .running(let process, _, _) where process.hasExited: nil
            case .running(let process, let deadline, let cache): try await ScriptingDictionary.liveDefinition(of: process, within: deadline, cachingAt: cache)
            case .file(let file): try DomainError<AppleEventReason>.catching(subject: file.path(percentEncoded: false)) { try file.ifPresent { try ScriptingDictionary(contentsOf: file) } }
            case .bundle(let bundle): try await ScriptingDictionary.definition(terminology: bundle).map(ScriptingDictionary.init(definition:))
            }
        }
    }

    // --- [CACHE]

    private struct Definition: Equatable, Sendable {
        let installation: Installation
        let resourceDates: [Date?]
        let running: ProcessInstance?
        let fallback: URL?
        let deadline: Duration?
    }

    private let cacheDirectory: URL?
    private var files: BoundedCache<URL, (modified: Date, dictionary: ScriptingDictionary)>
    private var bundles: BoundedCache<URL, (definition: Definition, reading: Task<Result<ScriptingDictionary, DomainError<AppleEventReason>>, Never>)>

    package init(cacheDirectory: URL? = nil, capacity: Int = 64) {
        self.cacheDirectory = cacheDirectory
        files = BoundedCache(capacity: capacity)
        bundles = BoundedCache(capacity: capacity)
    }

    // --- [READING]

    func dictionary(at file: URL) throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let key = file.standardizedFileURL
        let subject = key.path(percentEncoded: false)
        let modified = try DomainError<AppleEventReason>.catching(subject: subject) { try key.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        let dictionary =
            switch files[key] {
            case let hit? where hit.modified == modified: hit.dictionary
            case .some, nil: try ScriptingDictionary(contentsOf: key)
            }
        files[key] = modified.map { modified in (modified: modified, dictionary: dictionary) }
        return dictionary
    }

    package func dictionary(
        for installation: Installation, running processes: Set<ProcessInstance> = [], fallbackDefinition: URL? = nil, within deadline: Duration? = nil
    ) async throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let key = installation.url
        let installed = Bundle(url: key)
        let resources = [
            installation.scriptingDefinitionFile.flatMap { name in installed?.url(forResource: name, withExtension: URL(filePath: name).pathExtension.isEmpty ? "sdef" : nil) },
            installation.executableName.flatMap { name in installed?.url(forResource: name, withExtension: "sdef") }
        ].compactMap(\.self)
        let running = processes.lazy.filter { process in !process.hasExited }.max { first, second in (first.started, first.pid) < (second.started, second.pid) }
        let cache = cacheDirectory.flatMap { directory in
            installation.build.map { build in
                let fingerprint = Data((key.absoluteString + "\n" + build).utf8)
                return directory.appending(component: Hex.encode(SHA256.hash(data: fingerprint))).appendingPathExtension("sdef")
            }
        }
        let dates = (resources + [cache, fallbackDefinition].compactMap(\.self)).map { file in try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        let definition = Definition(installation: installation, resourceDates: dates, running: running, fallback: fallbackDefinition, deadline: deadline)
        let dynamic = installation.scriptingDefinitionIsDynamic
        let reading =
            switch bundles[key] {
            case let hit? where hit.definition == definition: hit.reading
            case .some, nil:
                Task.detached {
                    let declared = [Source.bundle(key)] + resources.map(Source.file)
                    let live = [running.map { process in Source.running(process, within: deadline, cache: cache) }, cache.map(Source.file), fallbackDefinition.map(Source.file)].compactMap(\.self)
                    let sources = dynamic ? live + declared : declared + live
                    return await Result { () async throws(DomainError<AppleEventReason>) in try await Self.read(sources[...], of: key) }
                }
            }
        bundles[key] = (definition, reading)
        let outcome = await reading.value
        switch (outcome, dynamic) {
        case (.success, false): break
        case (.failure, _), (.success, true): bundles[key] = bundles[key].flatMap { entry in entry.reading == reading ? nil : entry }
        }
        try DomainError<AppleEventReason>.catching(subject: key.path(percentEncoded: false)) { try Task.checkCancellation() }
        return try outcome.get()
    }

    private static func read(_ sources: ArraySlice<Source>, of bundle: URL, refused: DomainError<AppleEventReason>? = nil) async throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        switch sources.first {
        case nil: throw refused ?? DomainError<AppleEventReason>(file: bundle, reason: .undeclared)
        case let source?:
            switch await Result(catching: source.read) {
            case .success(let dictionary?): dictionary
            case .success(nil): try await read(sources.dropFirst(), of: bundle, refused: refused)
            case .failure(let failure) where failure.reason == .cancelled: throw failure
            case .failure(let failure) where failure.reason == .osa(AppleEventStatus(OSStatus(resNotFound))): try await read(sources.dropFirst(), of: bundle, refused: refused)
            case .failure(let failure): try await read(sources.dropFirst(), of: bundle, refused: refused ?? failure)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScriptingDictionary {
    fileprivate static func liveDefinition(of process: ProcessInstance, within deadline: Duration?, cachingAt cache: URL?) async throws(DomainError<AppleEventReason>) -> Self {
        let data = try await definition(of: NSAppleEventDescriptor(processIdentifier: process.pid), within: deadline)
        let dictionary = try Self(definition: data)
        do { try cache?.writeAtomically(data) } catch { Logger(label: String(reflecting: DictionaryCache.self)).error("cache write failed", error: error) }
        return dictionary
    }
}
