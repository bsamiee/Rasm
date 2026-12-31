internal import Foundation
internal import PackagePlugin

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main struct IncludePlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target _: any Target) throws(any Error) -> [Command] {
        let source = context.package.directoryURL.appending(path: "./Shade.txt").standardizedFileURL
        let include = context.pluginWorkDirectoryURL.appending(component: "Shade.inc")
        return [
            .buildCommand(
                displayName: "Prepare Shade.inc", executable: URL(filePath: "/bin/cp"), arguments: [source.path(percentEncoded: false), include.path(percentEncoded: false)], inputFiles: [source],
                outputFiles: [include])
        ]
    }
}
