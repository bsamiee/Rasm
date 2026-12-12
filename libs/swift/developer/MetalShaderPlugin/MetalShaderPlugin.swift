internal import Foundation
internal import PackagePlugin

// --- [TYPES] ---------------------------------------------------------------------------

private enum ShaderFile: String { case source = "metal", header = "h" }

// --- [MODELS] --------------------------------------------------------------------------

private struct ShaderManifest: Decodable {
    let library: String
    let config: String
    let flags: [String]
    let includes: [String]
    let headers: [String]
    let sources: [String]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func files(in folders: [URL]) throws -> [ShaderFile?: [URL]] {
    Dictionary(grouping: try folders.flatMap { folder in try FileManager.default.subpathsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted().map { folder.appending(path: $0) } }) {
        ShaderFile(rawValue: $0.pathExtension)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@main struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws -> [Command] {
        let manifestURL = target.directoryURL.appending(path: "shaders.json")
        let manifest = try JSONDecoder().decode(ShaderManifest.self, from: Data(contentsOf: manifestURL))
        let package = context.package.directoryURL
        let config = package.appending(path: manifest.config)
        let library = context.pluginWorkDirectoryURL.appending(path: "\(manifest.library).metallib")
        let shaders = target.directoryURL.appending(path: "Metal")
        let layouts = target.dependencies.compactMap { dependency -> URL? in
            switch dependency {
            case .target(let module as ClangSourceModuleTarget): module.publicHeadersDirectoryURL
            case .target(let module as SystemLibraryTarget): module.directoryURL
            case .target, .product: nil
            @unknown default: nil
            }
        }
        let includes = [shaders] + layouts + manifest.includes.map { package.appending(path: $0) }
        let compiled = try files(in: [shaders] + manifest.sources.map { package.appending(path: $0) })
        let included = try files(in: layouts + manifest.headers.map { package.appending(path: $0) })
        let sources = compiled[.source, default: []]
        let arguments: [String] =
            ["-sdk", "macosx", "metal", "--config", config.path(percentEncoded: false), "-mmacosx-version-min=27.0", "-gline-tables-only"] + manifest.flags
            + includes.flatMap { ["-I", $0.path(percentEncoded: false)] } + sources.map { $0.path(percentEncoded: false) } + ["-o", library.path(percentEncoded: false)]
        return [
            .buildCommand(
                displayName: "Compile Metal shaders to \(library.lastPathComponent)", executable: URL(filePath: "/usr/bin/xcrun"), arguments: arguments,
                inputFiles: [manifestURL, config] + sources + compiled[.header, default: []] + included[.header, default: []], outputFiles: [library])
        ]
    }
}
