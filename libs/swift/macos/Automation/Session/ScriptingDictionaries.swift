import AppKit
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

    package func dictionary(of installation: Installation) async throws(ApplicationFailure) -> ScriptingDictionary {
        let processes: Set<ProcessInstance> = Set(try NSWorkspace.shared.instances(of: installation.runs).map(\.process))
        let descriptor = DictionaryCache.Descriptor(
            url: installation.url,
            identifier: installation.identifier,
            build: installation.build,
            executableName: installation.executable?.lastPathComponent,
            scriptingDefinitionFile: installation.scriptingDefinitionFile,
            isDynamic: installation.scriptingDefinitionIsDynamic,
        )
        do throws(AppleEventFailure) {
            return try await cache.dictionary(for: descriptor, running: processes, fallbackDefinition: cachedDefinition(installation))
        } catch {
            throw ApplicationFailure(subject: installation.name, reason: .event(error))
        }
    }
}
