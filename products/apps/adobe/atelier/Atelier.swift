internal import Applications
internal import Automation
internal import Foundation

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main enum Atelier {
    @MainActor static func main() {
        var configuration = AutomationServer.Configuration()
        configuration.sessionPolicy.dictionaries = ScriptingDictionaries(.init(fallbackDefinition: cachedDefinition))
        AutomationServer.main(configuration: configuration)
    }

    @Sendable private static func cachedDefinition(of installation: Installation) -> URL? {
        switch installation.version?.split(separator: ".").prefix(2) {
        case let components? where !components.isEmpty:
            let version = components.joined(separator: ".")
            let baseName: String = installation.bundleName ?? installation.name
            let folderName: String = baseName.hasPrefix("Adobe ") ? baseName : "Adobe \(baseName)"
            let caches = URL.cachesDirectory.appending(component: folderName, directoryHint: .isDirectory)
            return FileManager.default.enumerator(at: caches, includingPropertiesForKeys: nil)?.lazy.compactMap { item in item as? URL }.first { file in
                file.pathExtension == "sdef" && file.deletingLastPathComponent().lastPathComponent == version
            }
        default: return nil
        }
    }
}
