import Applications
import Automation
import AutomationServer
import Foundation

// --- [COMPOSITION] ---------------------------------------------------------------------

@main
enum Atelier {
    // --- [DEFINITIONS]

    @Sendable
    private static func cachedDefinition(of installation: Installation) -> URL? {
        let version = installation.version.map { version in version.split(separator: ".").prefix(2).joined(separator: ".") }
        let folderName = "Adobe \(installation.bundleName ?? installation.name)"
        let caches = URL.cachesDirectory.appending(component: folderName, directoryHint: .isDirectory)
        return FileManager.default.enumerator(at: caches, includingPropertiesForKeys: nil)?.lazy.compactMap { item in item as? URL }
            .first { file in file.pathExtension == "sdef" && file.deletingLastPathComponent().lastPathComponent == version }
    }

    // --- [ENTRY]

    @MainActor static func main() { AutomationServer.main(cachedDefinition: cachedDefinition) }
}
