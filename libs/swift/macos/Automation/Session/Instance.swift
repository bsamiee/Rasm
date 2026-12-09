package import AppKit
import CasePathsCore
import Encoding
import Foundation
package import Host
package import Processes
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct Instance: Hashable, Sendable {
    package struct Snapshot: Encodable, Sendable {
        private enum CodingKeys: CodingKey {
            case instance, identifier, name, url, language, launchDate, usage, powerAssertions, state, listeningPorts
        }

        let instance: Instance
        let identifier: String
        let url: URL
        let language: Locale.Language?
        let usage: Result<ResourceUsage, Errno>?
        let powerAssertions: Result<[String: [String]], HostFailure>?
        let state: InstanceState
        let listeningPorts: Result<[in_port_t], Errno>

        package init(
            _ instance: Instance,
            state: InstanceState,
            language: Locale.Language? = nil,
            usage: Result<ResourceUsage, Errno>? = nil,
            powerAssertions: Result<[String: [String]], HostFailure>? = nil,
            listeningPorts: Result<[in_port_t], Errno>? = nil,
        ) throws(ApplicationFailure) {
            let subject: String = "process \(instance.process.pid)"
            guard let url = instance.url else { throw ApplicationFailure(subject: "bundle path of \(subject)", reason: .absent) }
            guard let identifier = instance.application.bundleIdentifier else { throw ApplicationFailure(subject: "bundle identifier of \(subject)", reason: .absent) }
            self.instance = instance
            self.identifier = identifier
            self.url = url
            self.language = language
            self.usage = usage
            self.powerAssertions = powerAssertions
            self.state = state
            self.listeningPorts = listeningPorts ?? (state.is(\.running) ? Result { () throws(Errno) -> [in_port_t] in try instance.process.listeningPorts() } : .success([]))
        }

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(instance.process, forKey: .instance)
            try fields.encode(identifier, forKey: .identifier)
            try fields.encodeIfPresent(instance.application.localizedName, forKey: .name)
            try fields.encode(url, forKey: .url)
            let minimal: String? = language?.minimalIdentifier
            try fields.encodeIfPresent(minimal, forKey: .language)
            try fields.encodeIfPresent(instance.application.launchDate, forKey: .launchDate)
            let used: EncodedResult<ResourceUsage>? = usage.map { read in EncodedResult(read) }
            try fields.encodeIfPresent(used, forKey: .usage)
            let asserted: EncodedResult<[String: [String]]>? = powerAssertions.map { read in EncodedResult(read) }
            try fields.encodeIfPresent(asserted, forKey: .powerAssertions)
            try fields.encode(state, forKey: .state)
            try fields.encode(EncodedResult(listeningPorts), forKey: .listeningPorts)
        }
    }

    package let application: NSRunningApplication
    package let process: ProcessInstance
}

extension Instance {
    package init(_ application: NSRunningApplication) throws(ApplicationFailure) {
        guard !application.isTerminated else { throw ApplicationFailure(subject: application.name, reason: .system(.noSuchProcess)) }
        do throws(Errno) { process = try ProcessInstance(of: application.processIdentifier) } catch { throw ApplicationFailure(subject: application.name, reason: .system(error)) }
        self.application = application
    }

    package var url: URL? {
        application.bundleURL.flatMap { bundle in
            bundle == application.executableURL ? nil : URL(filePath: bundle.resolvingSymlinksInPath().path(percentEncoded: false), directoryHint: .isDirectory)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRunningApplication {
    package var name: String { localizedName ?? bundleIdentifier ?? "the application" }
}

extension NSWorkspace {
    func instances(of matching: (NSRunningApplication) -> Bool) throws(ApplicationFailure) -> [Instance] {
        try runningApplications
            .map { application throws(ApplicationFailure) -> Instance? in
                guard matching(application) else { return nil }
                do throws(ApplicationFailure) {
                    return try Instance(application)
                } catch  where error.reason == .system(.noSuchProcess) {
                    return nil
                }
            }
            .compactMap(\.self)
    }
}
