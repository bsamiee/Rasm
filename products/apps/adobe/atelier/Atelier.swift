internal import Applications
internal import Automation
internal import Foundation

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main enum Atelier {
    @MainActor static func main() {
        var configuration = AutomationServer.Configuration()
        configuration.sessionPolicy.dictionaries = ScriptingDictionaries(.init(fallbackDefinition: cachedDefinitions))
        AutomationServer.main(configuration: configuration)
    }

    @Sendable private static func cachedDefinitions(of installation: Installation) -> [URL] {
        switch installation.version {
        case let version? where !version.isEmpty:
            let releases = [version, version.split(separator: ".", maxSplits: 2).prefix(2).joined(separator: ".")]
            let name = installation.bundleName ?? installation.name
            let directory = URL.cachesDirectory.appending(component: name.hasPrefix("Adobe ") ? name : "Adobe \(name)", directoryHint: .isDirectory)
            let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
            return files?.lazy.compactMap { $0 as? URL }.filter { $0.pathExtension == "sdef" }.compactMap { file in
                releases.firstIndex(of: file.deletingLastPathComponent().lastPathComponent).flatMap { rank in
                    (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true ? (file: file, rank: rank, path: file.path()) : nil
                }
            }.sorted { first, second in (first.rank, first.path) < (second.rank, second.path) }.map(\.file) ?? []
        default: return []
        }
    }
}
