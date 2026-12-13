internal import CasePathsCore
internal import Containers
internal import CoreServices.AE
internal import CryptoKit
internal import Encoding
internal import Files
package import Foundation
internal import Logging
package import Processes

// --- [SERVICES] ------------------------------------------------------------------------

package actor DictionaryCache {
    // --- [CONFIGURATION]

    package struct Configuration: Equatable, Sendable {
        package static let defaultCapacity = 64

        package var cacheDirectory: URL?
        package var fileCapacity: Int
        package var bundleCapacity: Int
        package var defaultDeadline: Duration?

        package init(cacheDirectory: URL? = nil, fileCapacity: Int = Self.defaultCapacity, bundleCapacity: Int = Self.defaultCapacity, defaultDeadline: Duration? = nil) {
            self.cacheDirectory = cacheDirectory
            self.fileCapacity = max(1, fileCapacity)
            self.bundleCapacity = max(1, bundleCapacity)
            self.defaultDeadline = defaultDeadline
        }
    }

    // --- [SOURCES]

    private enum Source {
        case running(ProcessInstance, within: Duration?, cache: URL?)
        case file(URL)
        case bundle(URL)

        func read() async throws(ApplicationError) -> ScriptingDictionary? {
            switch self {
            case .running(let process, _, _) where process.hasExited: nil
            case .running(let process, let deadline, let cache): try await DictionaryCache.liveDefinition(of: process, within: deadline, cachingAt: cache)
            case .file(let file): try ScriptingDictionary(ifPresent: file)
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

    private let configuration: Configuration
    private var files: BoundedCache<URL, (modified: Date, dictionary: ScriptingDictionary)>
    private var bundles: BoundedCache<URL, (definition: Definition, reading: Task<Result<ScriptingDictionary, ApplicationError>, Never>)>

    package init(configuration: Configuration = .init()) {
        self.configuration = configuration
        files = BoundedCache(capacity: configuration.fileCapacity)
        bundles = BoundedCache(capacity: configuration.bundleCapacity)
    }

    package init(cacheDirectory: URL? = nil, capacity: Int = Configuration.defaultCapacity) {
        self.init(configuration: Configuration(cacheDirectory: cacheDirectory, fileCapacity: capacity, bundleCapacity: capacity))
    }

    // --- [READING]

    func dictionary(at file: URL) throws(ApplicationError) -> ScriptingDictionary {
        let key = file.standardizedFileURL
        let modified = try ApplicationError.catching { try key.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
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
    ) async throws(ApplicationError) -> ScriptingDictionary {
        let key = installation.url
        let effectiveDeadline = deadline ?? configuration.defaultDeadline
        let installed = Bundle(url: key)
        let resources = [
            installation.scriptingDefinitionFile.flatMap { name in installed?.url(forResource: name, withExtension: URL(filePath: name).pathExtension.isEmpty ? "sdef" : nil) },
            installation.executableName.flatMap { name in installed?.url(forResource: name, withExtension: "sdef") }
        ].compactMap(\.self)
        let running = processes.lazy.filter { process in !process.hasExited }.max { first, second in (first.started, first.pid) < (second.started, second.pid) }
        let cache = configuration.cacheDirectory.flatMap { directory in
            installation.build.map { build in
                let fingerprint = Data((key.absoluteString + "\n" + build).utf8)
                return directory.appending(component: Hex.encode(SHA256.hash(data: fingerprint))).appendingPathExtension("sdef")
            }
        }
        let resourceFiles = resources + [cache, fallbackDefinition].compactMap(\.self)
        let dates = try resourceFiles.map { file throws(ApplicationError) -> Date? in
            let date: Date?? = try ApplicationError.catching { try file.ifPresent { try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate } }
            return date.flatMap(\.self)
        }
        let definition = Definition(installation: installation, resourceDates: dates, running: running, fallback: fallbackDefinition, deadline: effectiveDeadline)
        let dynamic = installation.scriptingDefinitionIsDynamic
        let reading =
            switch bundles[key] {
            case let hit? where hit.definition == definition: hit.reading
            case .some, nil:
                Task.detached {
                    let declared = [Source.bundle(key)] + resources.map(Source.file)
                    let live = [running.map { process in Source.running(process, within: effectiveDeadline, cache: cache) }, cache.map(Source.file), fallbackDefinition.map(Source.file)].compactMap(
                        \.self)
                    let sources = dynamic ? live + declared : declared + live
                    return await Result { () async throws(ApplicationError) in try await Self.read(sources[...], of: key) }
                }
            }
        bundles[key] = (definition, reading)
        let outcome = await reading.value
        let keep: Bool =
            switch outcome {
            case .success: !dynamic
            case .failure: false
            }
        bundles[key] = keep ? bundles[key] : bundles[key].flatMap { entry in entry.reading == reading ? nil : entry }
        try ApplicationError.catching { try Task.checkCancellation() }
        return try outcome.get()
    }

    private static func read(_ sources: ArraySlice<Source>, of bundle: URL, refused: ApplicationError? = nil) async throws(ApplicationError) -> ScriptingDictionary {
        switch sources.first {
        case nil: throw refused ?? ApplicationError(.undeclared)
        case let source?:
            switch await Result(catching: source.read) {
            case .success(let dictionary?): dictionary
            case .success(nil): try await read(sources.dropFirst(), of: bundle, refused: refused)
            case .failure(let failure) where failure.reason.is(\.cancelled): throw failure
            case .failure(let failure) where failure.reason[case: \.osa] == AppleEventStatus(OSStatus(resNotFound)): try await read(sources.dropFirst(), of: bundle, refused: refused)
            case .failure(let failure): try await read(sources.dropFirst(), of: bundle, refused: refused ?? failure)
            }
        }
    }

    private static func liveDefinition(of process: ProcessInstance, within deadline: Duration?, cachingAt cache: URL?) async throws(ApplicationError) -> ScriptingDictionary {
        let data = try await ScriptingDictionary.definition(of: NSAppleEventDescriptor(processIdentifier: process.pid), within: deadline)
        let dictionary = try ScriptingDictionary(definition: data)
        do throws(FileError) { try cache?.writeAtomically(data) } catch { Logger(label: String(reflecting: Self.self)).error("cache write failed", error: error) }
        return dictionary
    }
}
