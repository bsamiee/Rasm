import Applications
internal import Automation
import Foundation

// --- [COMPOSITION] ---------------------------------------------------------------------

@main enum Atelier {
    // --- [DEFINITIONS]

    @Sendable private static func cachedDefinition(of installation: Installation) -> URL? {
        guard let version = installation.version.map({ version in version.split(separator: ".").prefix(2).joined(separator: ".") }), !version.isEmpty else { return nil }
        let baseName: String = installation.bundleName ?? installation.name
        let folderName: String = baseName.hasPrefix("Adobe ") ? baseName : "Adobe \(baseName)"
        let caches = URL.cachesDirectory.appending(component: folderName, directoryHint: .isDirectory)
        return FileManager.default.enumerator(at: caches, includingPropertiesForKeys: nil)?.lazy.compactMap { item in item as? URL }.first { file in
            file.pathExtension == "sdef" && file.deletingLastPathComponent().lastPathComponent == version
        }
    }

    // --- [ENTRY]

    @MainActor static func main() { AutomationServer.main(cachedDefinition: cachedDefinition) }
}
