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
        let processes: Set<ProcessInstance> = try Result { () throws(ApplicationError) -> Set<ProcessInstance> in
            try Set(RunningApplication.all(matching: installation.runs).map(\.process))
        }
        .mapError(AutomationError.init)
        .get()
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
