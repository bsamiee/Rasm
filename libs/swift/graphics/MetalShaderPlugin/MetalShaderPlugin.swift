internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    fileprivate var filePath: String { path(percentEncoded: false) }

    fileprivate func files(_ extensions: Set<String>) -> [URL] {
        (FileManager.default.subpaths(atPath: filePath) ?? []).sorted().map { path in appending(path: path) }.filter { file in extensions.contains(file.pathExtension) }
    }

    fileprivate var shaderFiles: [URL] { files(["h", "hxx", "metal"]) }
}

extension Target {
    fileprivate var shaderFolder: URL { directoryURL.appending(path: "Metal", directoryHint: .isDirectory) }

    fileprivate var shaderFolders: [URL] { [shaderFolder].filter { folder in !folder.shaderFiles.isEmpty } }

    fileprivate var publicHeaders: URL { (self as? ClangSourceModuleTarget)?.publicHeadersDirectoryURL ?? directoryURL }

    fileprivate var nativeDependencies: [any Target] {
        dependencies.flatMap { dependency -> [any Target] in
            switch dependency {
            case .target(let target): [target]
            case .product(let product): product.targets
            @unknown default: []
            }
        }.filter { module in !(module is SwiftSourceModuleTarget) }
    }

    fileprivate var compilerOptions: [String] {
        switch self {
        case let module as ClangSourceModuleTarget: module.preprocessorDefinitions.map { "-D\($0)" } + module.headerSearchPaths.map { "-I\(module.directoryURL.appending(path: $0).filePath)" }
        case let library as SystemLibraryTarget: library.compilerFlags
        default: []
        }
    }
}

extension [any Target] {
    fileprivate var uniqued: Self { indices.filter { index in firstIndex { module in module.id == self[index].id } == index }.map { index in self[index] } }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(any Error) -> [Command] {
        let client = URL(filePath: context.package.directoryURL.filePath, directoryHint: .isDirectory)
        let checkout = URL(filePath: #filePath).appending(path: "../../../../..", directoryHint: .isDirectory).standardizedFileURL
        let root = checkout.appending(path: "libs/cpp", directoryHint: .isDirectory)

        // --- [SHADERS]

        let dependencies = target.recursiveTargetDependencies.compactMap { module in module as? SwiftSourceModuleTarget }
        let inherited = dependencies.filter { module in module.compilationConditions.contains("METAL_SHADER_LIBRARY") }.flatMap(\.nativeDependencies)
        let native = target.nativeDependencies + inherited
        let owned = Set(target.nativeDependencies.map(\.directoryURL)).subtracting(inherited.map(\.directoryURL)).union([target.shaderFolder])
        let outputs = target.sourceModule.map { module in module.pluginGeneratedSources + module.pluginGeneratedResources } ?? []
        let generated = outputs.filter { file in file.pathExtension != "swift" }.sorted { first, second in first.filePath < second.filePath }
        let units = Set(owned.flatMap { folder in folder.files(["metal"]) } + generated.filter { file in file.pathExtension == "metal" }).map(\.filePath).sorted()

        // --- [HEADERS]

        let reachable = (native + native.flatMap(\.recursiveTargetDependencies)).uniqued
        let external = reachable.filter { module in !module.directoryURL.filePath.hasPrefix(root.filePath) }
        let published = external.map(\.publicHeaders)
        let headers = ([root] + external.map(\.directoryURL)).flatMap(\.shaderFiles)
        let interfaces = Set(native.map(\.directoryURL)).flatMap { folder in folder.files(["h"]) }.map(\.filePath).sorted()
        let shared = client.filePath.commonPrefix(with: checkout.filePath)
        let base = shared.prefix(through: shared.lastIndex(of: "/") ?? shared.startIndex)
        let digest =
            ["-Dinterface_root:PATH=\(base)", "-Dinterface_include:STRING=\((published + [root]).map(\.filePath).joined(separator: ";"))"]
            + (interfaces.isEmpty ? [] : ["-Dinterface_headers:STRING=\(interfaces.joined(separator: ";"))"])

        // --- [FLAGS]

        let textures = checkout.appending(path: ".config/metal-textures", directoryHint: .isDirectory)
        let override = client.appending(path: ".config/metal.cfg")
        let policy = FileManager.default.fileExists(atPath: override.filePath) ? override : checkout.appending(path: ".config/metal.cfg")
        let responses = target.shaderFolder.files(["cfg"])
        let folders = dependencies.flatMap(\.shaderFolders)
        let search = (target.shaderFolders + generated.map { file in file.deletingLastPathComponent() } + published + folders).map { folder in "-I\(folder.filePath)" }
        let options = reachable.flatMap(\.compilerOptions) + ["-I\(root.filePath)"] + responses.map { file in "@\(file.filePath)" }
        let tracked = ([policy] + responses).flatMap { file in ["-Xclang", "-fdepfile-entry=\(file.filePath)"] }
        let module = ["-fmodule-map-file=\(textures.appending(component: "module.modulemap").filePath)", "-include", textures.appending(component: "textures.h").filePath]
        let flags = ["--config", policy.filePath] + search + options + tracked + module

        // --- [COMMANDS]

        let script = checkout.appending(path: ".config/cmake/digest.cmake")
        let compiler = try context.tool(named: "MetalCompiler").url
        let constant = context.pluginWorkDirectoryURL.appending(component: "ShaderInterface.swift")
        let library = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
        let local = (target.shaderFolders + folders).flatMap(\.shaderFiles) + generated + responses + textures.files(["h", "modulemap"])
        let commands: [Command] = [
            .buildCommand(
                displayName: "Generate \(target.name) shader interface", executable: URL(filePath: "/usr/bin/env"),
                arguments: ["cmake"] + digest + ["-Dinterface_output:STRING=\(constant.filePath)", "-Dinterface_content:STRING=let shaderInterfaceDigest: UInt64 = 0x@digest@", "-P", script.filePath],
                inputFiles: headers + [script], outputFiles: [constant]),
            .buildCommand(
                displayName: "Compile \(target.name) Metal library", executable: compiler,
                arguments: [library.filePath, client.filePath, target.name, script.filePath, "--"] + digest + ["--"] + flags + ["--"] + units,
                inputFiles: headers + local + [policy, script, compiler], outputFiles: [library])
        ]
        return units.isEmpty ? [] : commands
    }
}
