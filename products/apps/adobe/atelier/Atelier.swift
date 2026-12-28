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
            return files?.compactMap { item -> (file: URL, rank: Int)? in
                switch item {
                case let file as URL where file.pathExtension == "sdef":
                    releases.firstIndex(of: file.deletingLastPathComponent().lastPathComponent).flatMap { rank in
                        (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true ? (file, rank) : nil
                    }
                default: nil
                }
            }.sorted { first, second in (first.rank, first.file.path()) < (second.rank, second.file.path()) }.map(\.file) ?? []
        default: return []
        }
    }
}
