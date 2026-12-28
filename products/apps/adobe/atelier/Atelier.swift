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
        guard let version = installation.version, !version.isEmpty else { return [] }
        let releases = [version, version.split(separator: ".", maxSplits: 2).prefix(2).joined(separator: ".")]
        let name = installation.bundleName ?? installation.name
        let directory = URL.cachesDirectory.appending(component: name.hasPrefix("Adobe ") ? name : "Adobe \(name)", directoryHint: .isDirectory)
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        return files?.compactMap { item -> (file: URL, rank: Int)? in
            guard let file = item as? URL, file.pathExtension == "sdef",
                let rank = releases.firstIndex(of: file.deletingLastPathComponent().lastPathComponent),
                (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { return nil }
            return (file, rank)
        }.sorted { ($0.rank, $0.file.path()) < ($1.rank, $1.file.path()) }.map(\.file) ?? []
    }
}
