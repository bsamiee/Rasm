package import Errors
package import AppleEvents
package import Applications
package import Foundation
internal import Processes

// --- [SERVICES] ------------------------------------------------------------------------

package actor ScriptingDictionaries {
    private let cache = DictionaryCache()
    private let cachedDefinition: @Sendable (Installation) -> URL?

    package init(cachedDefinition: @escaping @Sendable (Installation) -> URL?) { self.cachedDefinition = cachedDefinition }

    package func dictionary(of installation: Installation) async throws(DomainError<AutomationReason>) -> ScriptingDictionary {
        let processes: Set<ProcessInstance> = try DomainError<AutomationReason>.catching { try Set(RunningApplication.all(matching: installation.runs).map(\.process)) }
        let descriptor = DictionaryCache.Descriptor(
            url: installation.url, identifier: installation.identifier, build: installation.build, executableName: installation.executableName,
            scriptingDefinitionFile: installation.scriptingDefinitionFile, isDynamic: installation.scriptingDefinitionIsDynamic)
        return try await DomainError<AutomationReason>.catching(subject: installation.name) {
            try await cache.dictionary(for: descriptor, running: processes, fallbackDefinition: cachedDefinition(installation))
        }
    }
}
