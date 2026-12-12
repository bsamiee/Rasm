internal import CasePathsCore
package import Errors
internal import Files
package import Foundation
internal import Logging
package import Processes

// --- [SERVICES] ------------------------------------------------------------------------

package actor DictionaryCache {
    private enum Source {
        case running(pid_t, within: Duration?, cache: URL?)
        case file(URL)
        case bundle(URL)

        func read() async throws(DomainError<AppleEventReason>) -> ScriptingDictionary? {
            switch self {
            case .running(let pid, let deadline, let cache):
                try await DictionaryCache.parse(ScriptingDictionary.definition(of: NSAppleEventDescriptor(processIdentifier: pid), within: deadline), caching: cache)
            case .file(let file):
                try DomainError<AppleEventReason>.catching(subject: file.path(percentEncoded: false)) { try file.ifPresent { try Data(contentsOf: file) } }.map(ScriptingDictionary.init(definition:))
            case .bundle(let bundle): try await ScriptingDictionary.definition(terminology: bundle).map(ScriptingDictionary.init(definition:))
            }
        }
    }

    private static let logger = Logger(label: String(reflecting: DictionaryCache.self))
    private static let capacity = 64

    private var files = BoundedCache<URL, (modified: Date, dictionary: ScriptingDictionary)>(capacity: DictionaryCache.capacity)
    private var bundles = BoundedCache<URL, (build: String?, processes: Set<ProcessInstance>, reading: Task<Result<ScriptingDictionary, DomainError<AppleEventReason>>, Never>)>(
        capacity: DictionaryCache.capacity)

    package init() {}

    func dictionary(at file: URL) throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let key = file.standardizedFileURL
        let subject = key.path(percentEncoded: false)
        let modified = try DomainError<AppleEventReason>.catching(subject: subject) { try key.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        let dictionary =
            switch files[key] {
            case let hit? where hit.modified == modified: hit.dictionary
            case .some, nil: try ScriptingDictionary(definition: DomainError<AppleEventReason>.catching(subject: subject) { try Data(contentsOf: key) })
            }
        files[key] = modified.map { modified in (modified: modified, dictionary: dictionary) }
        return dictionary
    }

    package func dictionary(
        for bundle: URL, identifier: String, build: String? = nil, executableName: String? = nil, scriptingDefinitionFile: String? = nil, isDynamic: Bool = false,
        running processes: Set<ProcessInstance> = [], fallbackDefinition: URL? = nil, within deadline: Duration? = nil
    ) async throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let key = bundle.standardizedFileURL
        let reading =
            switch bundles[key] {
            case let hit? where hit.build == build && hit.processes == processes: hit.reading
            case .some, nil:
                Task.detached {
                    let installed = Bundle(url: bundle)
                    let cache = Bundle.main.bundleIdentifier.flatMap { server in build.map { build in URL.cachesDirectory.appending(components: server, identifier, "\(build).sdef") } }
                    let running = processes.filter { process in !process.hasExited }.max { first, second in (first.started, first.pid) < (second.started, second.pid) }
                    let resources: [(name: String?, suffix: String?)] = [(scriptingDefinitionFile, nil), (scriptingDefinitionFile, "sdef"), (executableName, "sdef")]
                    let statics: [Source?] =
                        resources.map { resource in resource.name.flatMap { name in installed?.url(forResource: name, withExtension: resource.suffix) }.map(Source.file) } + [
                            installed.map { installed in Source.bundle(installed.bundleURL) }
                        ]
                    let live: [Source?] = [running.map { process in Source.running(process.pid, within: deadline, cache: cache) }, cache.map(Source.file), fallbackDefinition.map(Source.file)]
                    return await Result { () async throws(DomainError<AppleEventReason>) in try await Self.read((isDynamic ? live + statics : statics + live).compactMap(\.self)[...], of: bundle) }
                }
            }
        bundles[key] = (build, processes, reading)
        let outcome = await reading.value
        bundles[key] = bundles[key].flatMap { entry in outcome.is(\.failure) && entry.reading == reading ? nil : entry }
        return try outcome.get()
    }

    private static func read(_ sources: ArraySlice<Source>, of bundle: URL, refused: DomainError<AppleEventReason>? = nil) async throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        switch sources.first {
        case nil: throw refused ?? DomainError<AppleEventReason>(file: bundle, reason: .undeclared)
        case let source?:
            switch await Result(catching: source.read) {
            case .success(let dictionary?): dictionary
            case .success(nil): try await read(sources.dropFirst(), of: bundle, refused: refused)
            case .failure(let failure) where failure.reason.is(\.cancelled): throw failure
            case .failure(let failure): try await read(sources.dropFirst(), of: bundle, refused: refused ?? failure)
            }
        }
    }

    private static func parse(_ definition: Data, caching cache: URL?) throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let dictionary = try ScriptingDictionary(definition: definition)
        _ = cache.flatMap { cache in Result { () throws(DomainError<FileReason>) in try cache.writeAtomically(definition) }[case: \.failure] }.map { error in
            logger.error("cache write failed", error: error)
        }
        return dictionary
    }
}
