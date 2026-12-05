import CasePathsCore
import CoreServices
import Files
package import Foundation
import Logging
package import Processes

// --- [SERVICES] ------------------------------------------------------------------------

package actor DictionaryCache {
    package struct Descriptor: Sendable {
        package let url: URL
        package let identifier: String
        package let build: String?
        package let executableName: String?
        package let scriptingDefinitionFile: String?
        package let isDynamic: Bool

        package init(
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
        case aete(URL)
    }

    private struct StaticEntry {
        let modified: Date?
        let dictionary: ScriptingDictionary
    }

    private static let logger = Logger(label: String(reflecting: DictionaryCache.self))

    private var staticFiles: [URL: StaticEntry] = [:]
    private var bundles: [URL: (build: String?, processes: Set<ProcessInstance>, reading: Task<Result<ScriptingDictionary, AppleEventFailure>, Never>)] = [:]

    package init() {}

    package func dictionary(at file: URL) throws(AppleEventFailure) -> ScriptingDictionary {
        let key = file.standardizedFileURL
        let modified = try? key.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let hit = staticFiles[key], hit.modified == modified, modified != nil { return hit.dictionary }
        let data: Data
        do { data = try Data(contentsOf: key) } catch {
            throw AppleEventFailure(subject: key.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
        let parsed = try ScriptingDictionary(definition: data)
        staticFiles[key] = StaticEntry(modified: modified, dictionary: parsed)
        return parsed
    }

    package func dictionary(
        for descriptor: Descriptor,
        running processes: Set<ProcessInstance> = [],
        fallbackDefinition: URL? = nil,
    ) async throws(AppleEventFailure) -> ScriptingDictionary {
        let key = descriptor.url.standardizedFileURL
        let reading =
            switch bundles[key] {
                case .some(let hit) where hit.build == descriptor.build && hit.processes == processes: hit.reading
                case .some, .none:
                    Task {
                        await Result { () async throws(AppleEventFailure) in
                            let live = processes.filter { process in !process.hasExited }.max { first, second in (first.started, first.pid) < (second.started, second.pid) }?.pid
                            return try await Self.load(descriptor, running: live, fallbackDefinition: fallbackDefinition)
                        }
                    }
            }
        bundles[key] = (descriptor.build, processes, reading)
        let read = await reading.value
        if read.is(\.failure), bundles[key]?.reading == reading { bundles[key] = nil }
        return try read.get()
    }

    private static func load(_ descriptor: Descriptor, running pid: pid_t?, fallbackDefinition: URL?) async throws(AppleEventFailure) -> ScriptingDictionary {
        let bundle = Bundle(url: descriptor.url)
        let cache = Bundle.main.bundleIdentifier.flatMap { server in
            descriptor.build.map { build in URL.cachesDirectory.appending(components: server, descriptor.identifier, "\(build).sdef") }
        }
        let statics: [Source?] = [
            descriptor.scriptingDefinitionFile.flatMap { name in bundle?.url(forResource: name, withExtension: URL(filePath: name).pathExtension.isEmpty ? "sdef" : nil) }.map(Source.sdef),
            descriptor.executableName.flatMap { name in bundle?.url(forResource: name, withExtension: "sdef") }.map(Source.sdef),
            descriptor.executableName.flatMap { name in bundle?.url(forResource: name, withExtension: "rsrc") }.map(Source.aete),
        ]
        let live: [Source?] = [pid.map(Source.running), cache.map(Source.sdef), fallbackDefinition.map(Source.sdef)]
        var refusal: AppleEventFailure?
        for source in (descriptor.isDynamic ? live + statics : statics + live).compactMap(\.self) {
            let read: Result<(dictionary: ScriptingDictionary, raw: Data?)?, AppleEventFailure> = await Result {
                () async throws(AppleEventFailure) -> (dictionary: ScriptingDictionary, raw: Data?)? in
                switch source {
                    case .running(let process):
                        let data = try await ScriptingDictionary.definition(of: NSAppleEventDescriptor(processIdentifier: process))
                        return (try ScriptingDictionary(definition: data), data)
                    case .sdef(let file):
                        let contents: Result<Data?, any Error> = Result { try file.ifPresent { try Data(contentsOf: file) } }
                        let data = try contents.mapError { error in AppleEventFailure(subject: file.path(percentEncoded: false), reason: .foundation(error as NSError)) }.get()
                        return try data.map { data throws(AppleEventFailure) in (try ScriptingDictionary(definition: data), nil) }
                    case .aete(let resource):
                        let data = try await ScriptingDictionary.definition(terminology: resource)
                        return (try ScriptingDictionary(definition: data), nil)
                }
            }
            switch (read, cache) {
                case (.success(nil), _): continue
                case (.success(.some((let dictionary, let raw?))), .some(let cache)):
                    do {
                        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try raw.write(to: cache, options: .atomic)
                    } catch {
                        logger.error("cache write failed", error: AppleEventFailure(subject: cache.path(percentEncoded: false), reason: .foundation(error as NSError)))
                    }
                    return dictionary
                case (.success(.some((let dictionary, _))), _): return dictionary
                case (.failure(let failure), _) where failure.reason.is(\.cancelled): throw failure
                case (.failure(let failure), _) where failure.reason == .osa(AppleEventFailure.Status(OSStatus(resNotFound))): continue
                case (.failure(let failure), _): refusal = refusal ?? failure
            }
        }
        throw refusal ?? AppleEventFailure(subject: descriptor.url.path(percentEncoded: false), reason: .undeclared)
    }
}
