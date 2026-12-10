package import AppleEvents
package import Applications
package import Foundation
import Processes

// --- [SERVICES] ------------------------------------------------------------------------

package actor ScriptingDictionaries {
    private let cache = DictionaryCache()
    private let cachedDefinition: @Sendable (Installation) -> URL?

    package init(cachedDefinition: @escaping @Sendable (Installation) -> URL?) {
        self.cachedDefinition = cachedDefinition
    }

    package func dictionary(of installation: Installation) async throws(AutomationError) -> ScriptingDictionary {
        let processes: Set<ProcessInstance> =
            switch Result(catching: { () throws(ApplicationError) in try Set(RunningApplication.all(matching: installation.runs).map(\.process)) }) {
                case .success(let processes): processes
                case .failure(let error): throw AutomationError(error)
            }
        let descriptor = DictionaryCache.Descriptor(
            url: installation.url,
            identifier: installation.identifier,
            build: installation.build,
            executableName: installation.executableName,
            scriptingDefinitionFile: installation.scriptingDefinitionFile,
            isDynamic: installation.scriptingDefinitionIsDynamic,
        )
        do throws(AppleEventError) {
            return try await cache.dictionary(for: descriptor, running: processes, fallbackDefinition: cachedDefinition(installation))
        } catch {
            throw AutomationError(subject: installation.name, reason: .event(error))
        }
    }
}
