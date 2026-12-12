internal import Foundation
internal import PackagePlugin

// --- [COMPOSITION] ---------------------------------------------------------------------

@main struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws -> [Command] {
        let root = target.directoryURL.appending(component: "Metal", directoryHint: .isDirectory)
        let output = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
        let libraries = target.dependencies.compactMap { dependency -> URL? in
            switch dependency {
            case .target(let library as ClangSourceModuleTarget): library.publicHeadersDirectoryURL
            case .target(let library as SystemLibraryTarget): library.directoryURL
            default: nil
            }
        }
        let dependencies = target.recursiveTargetDependencies
        let modules = dependencies.compactMap { $0 as? ClangSourceModuleTarget }
        let headers = modules.compactMap(\.publicHeadersDirectoryURL) + dependencies.compactMap { dependency -> URL? in
            return switch dependency {
            case let library as SystemLibraryTarget: library.directoryURL
            case let module as SwiftSourceModuleTarget: module.directoryURL.appending(component: "Metal", directoryHint: .isDirectory)
            default: nil
            }
        }.filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
        let includes = [root] + headers + modules.flatMap { module in
            module.headerSearchPaths.map { URL(filePath: $0, directoryHint: .isDirectory, relativeTo: module.directoryURL).standardizedFileURL }
        }
        let configs = [context.package.directoryURL.appending(path: ".config/xcode/metal.cfg"), root.appending(component: "metal.rsp")]
            .filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
        let files = try Set([root] + headers).flatMap { directory in
            let compiled = directory == root || libraries.contains(directory)
            return try FileManager.default.subpathsOfDirectory(atPath: directory.path(percentEncoded: false)).compactMap { path -> URL? in
                let file = directory.appending(path: path)
                return switch file.pathExtension {
                case "metal" where compiled: file
                case "h", "hpp", "metalh": file
                default: nil
                }
            }
        }.sorted { $0.path(percentEncoded: false) < $1.path(percentEncoded: false) }
        let options = configs.flatMap { file in
            let path = file.path(percentEncoded: false)
            return file.pathExtension == "rsp" ? ["@\(path)"] : ["--config", path]
        } + includes.flatMap { ["-I", $0.path(percentEncoded: false)] }
        let sources = files.filter { $0.pathExtension == "metal" }.map { $0.path(percentEncoded: false) }
        let arguments = ["-sdk", "macosx", "metal"] + options + sources + ["-o", output.path(percentEncoded: false)]
        return [
            .buildCommand(
                displayName: "Compile \(target.name) Metal library", executable: URL(filePath: "/usr/bin/xcrun"), arguments: arguments,
                inputFiles: configs + files, outputFiles: [output])
        ]
    }
}
