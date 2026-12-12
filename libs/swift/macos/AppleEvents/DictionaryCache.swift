internal import Carbon.OpenScripting
internal import CasePathsCore
internal import CoreServices.AE
package import Errors
internal import Files
package import Foundation
internal import Logging
package import Processes

// --- [SERVICES] ------------------------------------------------------------------------

package actor DictionaryCache {
    private enum Source {
        case running(pid_t, cache: URL?)
        case sdef(URL)
        case bundle(URL)

        func read() async throws(DomainError<AppleEventReason>) -> ScriptingDictionary? {
            switch self {
            case .running(let pid, let cache):
                try await DictionaryCache.parse(
                    NSAppleEventDescriptor.send(.event(class: AEEventClass(kASAppleScriptSuite), id: AEEventID(0x6773_6466), target: NSAppleEventDescriptor(processIdentifier: pid))) { reply in
                        (reply.coerce(toDescriptorType: DescType(typeUTF8Text)) ?? reply).data
                    }, caching: cache)
            case .sdef(let file):
                try DomainError<AppleEventReason>.catching(subject: file.path(percentEncoded: false)) { try file.ifPresent { try Data(contentsOf: file) } }.map {
                    definition throws(DomainError<AppleEventReason>) in try DictionaryCache.parse(definition)
                }
            case .bundle(let bundle):
                try await DictionaryCache.parse(
                    withTaskExecutorPreference(appleEventQueue) { () -> Result<Data, DomainError<AppleEventReason>> in
                        var copied: Unmanaged<CFData>?
                        let status = unsafe OSACopyScriptingDefinitionFromURL(bundle as CFURL, Int32(kOSAModeNull), &copied)
                        return switch (status, unsafe copied?.takeRetainedValue() as Data?) {
                        case (noErr, let definition?): .success(definition)
                        case (noErr, nil): .failure(.init(file: bundle, reason: .undeclared))
                        case (let failure, _): .failure(.init(file: bundle, reason: .osa(AppleEventStatus(failure))))
                        }
                    }.get())
            }
        }
    }

    private static let logger = Logger(label: String(reflecting: DictionaryCache.self))

    private var files = BoundedCache<URL, (modified: Date?, dictionary: ScriptingDictionary)>(capacity: 64)
    private var bundles = BoundedCache<URL, (build: String?, processes: Set<ProcessInstance>, reading: Task<Result<ScriptingDictionary, DomainError<AppleEventReason>>, Never>)>(capacity: 64)

    package init() {}

    package func dictionary(at file: URL) throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let key = file.standardizedFileURL
        let subject = key.path(percentEncoded: false)
        let modified = try DomainError<AppleEventReason>.catching(subject: subject) { try key.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        let entry =
            switch (files[key], modified) {
            case let (hit?, modified?) where hit.modified == modified: hit
            case (_, _): try (modified: modified, dictionary: Self.parse(DomainError<AppleEventReason>.catching(subject: subject) { try Data(contentsOf: key) }))
            }
        files[key] = entry
        return entry.dictionary
    }

    package func dictionary(
        for bundle: (url: URL, identifier: String, build: String?, executableName: String?, scriptingDefinitionFile: String?, isDynamic: Bool), running processes: Set<ProcessInstance> = [],
        fallbackDefinition: URL? = nil
    ) async throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let key = bundle.url.standardizedFileURL
        let reading =
            switch bundles[key] {
            case let hit? where hit.build == bundle.build && hit.processes == processes: hit.reading
            case _:
                Task.detached {
                    let installed = Bundle(url: bundle.url)
                    let cache = Bundle.main.bundleIdentifier.flatMap { server in bundle.build.map { build in URL.cachesDirectory.appending(components: server, bundle.identifier, "\(build).sdef") } }
                    let running = processes.filter { process in !process.hasExited }.max { first, second in (first.started, first.pid) < (second.started, second.pid) }
                    let statics: [Source?] = [
                        bundle.scriptingDefinitionFile.flatMap { name in installed?.url(forResource: name, withExtension: URL(filePath: name).pathExtension.isEmpty ? "sdef" : nil) }.map(Source.sdef),
                        bundle.executableName.flatMap { name in installed?.url(forResource: name, withExtension: "sdef") }.map(Source.sdef),
                        installed.map { installed in Source.bundle(installed.bundleURL) }
                    ]
                    let live: [Source?] = [running.map { process in Source.running(process.pid, cache: cache) }, cache.map(Source.sdef), fallbackDefinition.map(Source.sdef)]
                    return await Result { () async throws(DomainError<AppleEventReason>) in
                        try await Self.read((bundle.isDynamic ? live + statics : statics + live).compactMap(\.self)[...], of: bundle.url)
                    }
                }
            }
        bundles[key] = (bundle.build, processes, reading)
        let outcome = await reading.value
        bundles[key] =
            switch (outcome, bundles[key]) {
            case (.failure, let entry?) where entry.reading == reading: nil
            case (_, let entry): entry
            }
        return try outcome.get()
    }

    private static func read(_ sources: ArraySlice<Source>, of bundle: URL) async throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let rest = { () async throws(DomainError<AppleEventReason>) in try await read(sources.dropFirst(), of: bundle) }
        return switch sources.first {
        case nil: throw DomainError<AppleEventReason>(subject: bundle.path(percentEncoded: false), reason: .undeclared)
        case let source?:
            switch await Result(catching: source.read) {
            case .success(let dictionary?): dictionary
            case .failure(let failure) where failure.reason.is(\.cancelled): throw failure
            case .success(nil): try await rest()
            case .failure(let failure) where failure.reason == .osa(AppleEventStatus(OSStatus(resNotFound))): try await rest()
            case .failure(let failure): try await Result(catching: rest).mapError { later in later.reason.is(\.cancelled) ? later : failure }.get()
            }
        }
    }

    private static func parse(_ definition: Data, caching cache: URL? = nil) throws(DomainError<AppleEventReason>) -> ScriptingDictionary {
        let dictionary = try ScriptingDictionary(definition: definition)
        do throws(DomainError<FileReason>) { try cache?.writeAtomically(definition) } catch { logger.error("cache write failed", error: error) }
        return dictionary
    }
}
