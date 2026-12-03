import AppKit
package import AppleEvents
import CasePathsCore
import Files
package import Foundation
import Logging
import Processes

// --- [CONSTANTS] -----------------------------------------------------------------------

private let caching = Logger(label: String(reflecting: ScriptingDictionaries.self))

// --- [MODELS] --------------------------------------------------------------------------

private enum DefinitionSource {
    case running(pid_t)
    case sdef(URL)
    case scriptSuites(Bundle)
    case aete(URL)
}

// --- [SERVICES] ------------------------------------------------------------------------

package actor ScriptingDictionaries {
    private let cachedDefinition: @Sendable (Installation) -> URL?
    private var held: [URL: (build: String?, processes: Set<ProcessInstance>, reading: Task<Result<ScriptingDictionary, AppleEventFailure>, Never>)] = [:]

    package init(cachedDefinition: @escaping @Sendable (Installation) -> URL?) {
        self.cachedDefinition = cachedDefinition
    }

    package func dictionary(of installation: Installation) async throws(ApplicationFailure) -> ScriptingDictionary {
        let processes: Set<ProcessInstance> = Set(try NSWorkspace.shared.instances(of: installation.runs).map(\.process))
        let reading =
            switch held[installation.url] {
                case .some(let hit) where hit.build == installation.build && hit.processes == processes: hit.reading
                case .some, .none:
                    Task { [cachedDefinition] in
                        await Result { () async throws(AppleEventFailure) in
                            try await installation.scriptingDictionary(running: processes.first?.pid, cachedDefinition: cachedDefinition(installation))
                        }
                    }
            }
        held[installation.url] = (installation.build, processes, reading)
        let read = await reading.value
        if read.is(\.failure), held[installation.url]?.reading == reading { held[installation.url] = nil }
        return try read.mapError { (failure: AppleEventFailure) -> ApplicationFailure in ApplicationFailure(subject: installation.name, reason: .event(failure)) }.get()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    func scriptingDictionary(running: pid_t?, cachedDefinition: URL?) async throws(AppleEventFailure) -> ScriptingDictionary {
        let (bundle, named) = (Bundle(url: url), executable?.lastPathComponent)
        let cache = Bundle.main.bundleIdentifier.flatMap { server in build.map { build in URL.cachesDirectory.appending(components: server, identifier, "\(build).sdef") } }
        let statics: [DefinitionSource?] = [
            scriptingDefinitionFile.flatMap { name in bundle?.url(forResource: name, withExtension: URL(filePath: name).pathExtension.isEmpty ? "sdef" : nil) }.map(DefinitionSource.sdef),
            named.flatMap { name in bundle?.url(forResource: name, withExtension: "sdef") }.map(DefinitionSource.sdef),
            bundle?.url(forResource: nil, withExtension: "scriptSuite").flatMap { _ in bundle }.map(DefinitionSource.scriptSuites),
            named.flatMap { name in bundle?.url(forResource: name, withExtension: "rsrc") }.map(DefinitionSource.aete),
        ]
        let live: [DefinitionSource?] = [running.map(DefinitionSource.running), cache.map(DefinitionSource.sdef), cachedDefinition.map(DefinitionSource.sdef)]
        var refusal: AppleEventFailure?
        for source in (scriptingDefinitionIsDynamic ? live + statics : statics + live).compactMap(\.self) {
            let read: Result<(dictionary: ScriptingDictionary, raw: Data?)?, AppleEventFailure> = await Result {
                () async throws(AppleEventFailure) -> (dictionary: ScriptingDictionary, raw: Data?)? in
                switch source {
                    case .running(let process):
                        let data = try await ScriptingDictionary.definition(of: NSAppleEventDescriptor(processIdentifier: process))
                        return (try ScriptingDictionary(definition: data), data)
                    case .sdef(let file):
                        let contents: Result<Data?, any Error> = Result { () throws -> Data? in try file.ifPresent { () throws -> Data in try Data(contentsOf: file) } }
                        let data = try contents.mapError { (error: any Error) -> AppleEventFailure in
                            AppleEventFailure(subject: file.path(percentEncoded: false), reason: .foundation(error as NSError))
                        }.get()
                        return try data.map { data throws(AppleEventFailure) in (try ScriptingDictionary(definition: data), nil) }
                    case .scriptSuites(let bundle):
                        return (try ScriptingDictionary(suites: bundle), nil)
                    case .aete(let resource):
                        let data = try await ScriptingDictionary.definition(terminology: resource)
                        return (try ScriptingDictionary(definition: data), nil)
                }
            }
            switch (read, source, cache) {
                case (.success(nil), _, _): continue
                case (.success(let loaded?), .running, .some(let cache)):
                    if let raw = loaded.raw {
                        do {
                            try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try raw.write(to: cache, options: .atomic)
                        } catch {
                            caching.error("cache write failed", error: AppleEventFailure(subject: cache.path(percentEncoded: false), reason: .foundation(error as NSError)))
                        }
                    }
                    return loaded.dictionary
                case (.success(let loaded?), _, _): return loaded.dictionary
                case (.failure(let failure), _, _) where failure.reason.is(\.cancelled): throw failure
                case (.failure(let failure), _, _) where failure.reason == .osa(AppleEventFailure.Status(OSStatus(resNotFound))): continue
                case (.failure(let failure), _, _): refusal = refusal ?? failure
            }
        }
        throw refusal ?? AppleEventFailure(subject: url.path(percentEncoded: false), reason: .undeclared)
    }
}
