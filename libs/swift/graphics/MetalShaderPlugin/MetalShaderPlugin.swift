internal import Foundation
internal import PackagePlugin

// --- [TYPES] ---------------------------------------------------------------------------

private struct ShaderSources {
    let module: NativeModule
    let files: [URL]
    let owned: [URL]
    let manifests: [URL]
    let bases: [URL]
    let published: URL?

    init(_ module: NativeModule, in graph: NativeModules) throws(any Error) {
        self.module = module
        let directory = module.directory
        let manifest = directory.appending(component: "CMakeLists.txt")
        let build = try graph.manifest(at: manifest)
        let physical = directory.resolvingSymlinksInPath()
        let broad = physical.isSystem || graph.root.lies(in: physical) || graph.dependencies.contains { $0.directoryURL.lies(in: physical) }
        let tree =
            try broad
            ? (module.clang?.sourceFiles.filter { $0.type != .resource }.map(\.url) ?? []) + graph.scopedFiles(in: [module.headers], skippingHidden: true)
            : graph.files(in: directory, skippingHidden: true)
        let nested = tree.filter { $0.lastPathComponent == manifest.lastPathComponent && $0.filePath != manifest.filePath }
        let boundaries = build == nil ? [] : nested.map { $0.deletingLastPathComponent() }
        let globs = (build?.calls ?? []).filter { $0.name == "file" && $0.arguments.first == "GLOB_RECURSE" }.flatMap(\.arguments).map(CMake.literal)
        func resolve(_ path: String) -> URL { path.hasPrefix("/") ? URL(filePath: path, directoryHint: .notDirectory) : directory.appending(path: path, directoryHint: .notDirectory) }
        let recursive = globs.filter { !$0.contains("$") && ($0 == "*.metal" || $0.hasSuffix("/*.metal")) }.map { resolve($0).deletingLastPathComponent() }
        let listed = try (build?.paths() ?? []).filter { !$0.contains("$") }.map(resolve).filter { file in try file.isShaderInput && file.isSource }
        let candidates = tree.filter(\.isShaderInput)
        files = candidates + listed
        owned = candidates.filter { file in !boundaries.contains(where: file.lies(in:)) || file.pathExtension == "metal" && recursive.contains(where: file.lies(in:)) } + listed
        manifests = nested + module.maps + (build == nil ? [] : [manifest])
        bases = (build?.paths(bases: true) ?? []).filter { !$0.contains("$") }.map(resolve)
        published = build == nil || !physical.lies(in: graph.root) ? module.target?.shaderHeaders : nil
    }

    var seeds: [URL] {
        let excluded = Set(module.excluded.map { $0.resolvingSymlinksInPath() })
        return owned.filter { $0.pathExtension == "h" }.map { $0.resolvingSymlinksInPath() }.filter { !excluded.contains($0) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    fileprivate var isShaderInput: Bool { isHeader || pathExtension == "metal" }

    fileprivate var isSource: Bool {
        get throws(any Error) {
            switch try resolvingSymlinksInPath().kind {
            case .regular: true
            case .directory: false
            default: throw PluginError.declaration(self, "shader input")
            }
        }
    }
}

extension SwiftSourceModuleTarget { fileprivate var metal: URL { directoryURL.appending(component: "Metal", directoryHint: .isDirectory) } }

extension Target { fileprivate var shaderHeaders: URL? { (self as? ClangSourceModuleTarget)?.publicHeadersDirectoryURL ?? (self as? SystemLibraryTarget)?.directoryURL } }

extension NativeModules {
    fileprivate func commands(for target: SwiftSourceModuleTarget, context: PluginContext) throws(any Error) -> [Command] {
        let dependencies = target.recursiveTargetDependencies.compactMap { $0 as? SwiftSourceModuleTarget }
        let inherited = dependencies.filter { $0.compilationConditions.contains("METAL_SHADER_LIBRARY") }.flatMap(\.native).distinct(by: \.id)
        let supplied = Set(inherited.map(\.id))
        let owners = target.native.filter { !supplied.contains($0.id) }
        let linked = try owners.map { try ShaderSources(module($0), in: self) }
        let own = try [target.metal].filter { try $0.kind != nil }
        let resources = Set(target.sourceFiles.filter { $0.type == .resource }.map(\.url.filePath))
        let local = try own.flatMap { try files(in: $0, skippingHidden: true) }.filter { !resources.contains($0.filePath) }
        let generated = (target.pluginGeneratedSources + target.pluginGeneratedResources.ordered).filter(\.isShaderInput).distinct(by: \.filePath)
        let outputs = Set(generated.map(\.filePath))
        let declared = try target.sourceFiles.filter { file in
            try file.type != .resource && (file.type == .header || file.url.isShaderInput) && !outputs.contains(file.url.filePath) && file.url.isSource
        }.map(\.url)
        let sources = (local + linked.flatMap(\.owned) + declared).filter { $0.pathExtension == "metal" }.ordered
        let units = sources.distinct { $0.resolvingSymlinksInPath() }
        let produced = generated.filter { $0.pathExtension == "metal" }
        try Task.checkCancellation()
        func build() throws(any Error) -> [Command] {
            let client = context.package.directoryURL.resolvingSymlinksInPath()
            let direct = owners + inherited
            let indirect = direct.flatMap(\.recursiveTargetDependencies).filter { $0 is ClangSourceModuleTarget || $0 is SystemLibraryTarget }
            let selected = (direct + indirect).distinct(by: \.id)
            let native = try linked + selected.dropFirst(linked.count).map { try ShaderSources(module($0), in: self) }
            let modules = native.map(\.module)
            let published = native.compactMap(\.published)
            let folders = try dependencies.map(\.metal).filter { try $0.kind != nil }
            let shaders = declared.filter { $0.pathExtension == "metal" }
            let parents = (shaders + declared).map { $0.deletingLastPathComponent() }.distinct(by: \.filePath)
            let localRoots = own + generated.map { $0.deletingLastPathComponent() } + parents
            let paths = modules.flatMap(\.search) + native.flatMap(\.bases)
            let shared = try [root].filter { try $0.resolvingSymlinksInPath().kind == .directory }
            let selectedIDs = Set(selected.map(\.id))
            let exposed = visible.filter { !selectedIDs.contains($0.id) }
            let search = paths + shared + exposed.compactMap(\.shaderHeaders)
            let headers = (published + search).distinct(by: \.filePath)
            let metal = (localRoots + published + folders + search).distinct(by: \.filePath)
            let system = try modules.flatMap { try $0.options() }.filter { $0.flag != "-include" }
            let options = (metal.map { "-I\($0.filePath)" } + system.map { $0.flag + $0.file.filePath } + modules.flatMap(\.definitions)).distinct(by: \.self)

            // --- [INPUTS]

            let trees = modules.map { ($0.directory, $0.directory.resolvingSymlinksInPath()) }
            let unselected = Set(exposed.map { $0.directoryURL.resolvingSymlinksInPath() })
            let extra = headers.filter { directory in
                let physical = directory.resolvingSymlinksInPath()
                return !unselected.contains(physical) && !trees.contains { logical, root in directory.lies(in: logical) && physical.lies(in: root) }
            }
            let candidates = try native.flatMap(\.files) + scopedFiles(in: extra, skippingHidden: true).filter(\.isShaderInput)
            let seeds = native.flatMap(\.seeds).ordered
            let reached = try includes(from: seeds, in: headers, generated: generated)
            let declarations = (candidates.filter(\.isHeader) + reached).distinct(by: \.filePath)
            let locations = ([checkout] + trees.map(\.1) + declarations.map { $0.resolvingSymlinksInPath() }).filter { !$0.isSystem }
            let base = client.parents.first { directory in locations.allSatisfy { $0.lies(in: directory) } } ?? client
            let digest = try InterfaceDigest(self, root: base, search: headers, headers: seeds, reading: declarations + native.flatMap(\.manifests))
            let override = client.appending(path: ".config/metal.cfg")
            let policy = try override.kind == nil ? checkout.appending(path: ".config/metal.cfg") : override
            let configuration = [policy] + local.filter { $0.pathExtension == "cfg" }.ordered
            let textures = checkout.appending(path: ".config/metal-textures", directoryHint: .isDirectory)
            let textureFiles = try files(in: textures, skippingHidden: true).ordered
            let map = textures.appending(component: "module.modulemap")
            let identity = map.resolvingSymlinksInPath().filePath
            let entry = textureFiles.first { $0.resolvingSymlinksInPath().filePath == identity } ?? map
            let moduleFiles = [entry] + textureFiles.filter { $0.resolvingSymlinksInPath().filePath != identity }
            let nearby = try scopedFiles(in: folders + parents, skippingHidden: true).filter { $0.isShaderInput && !resources.contains($0.filePath) }
            let textual = try includes(from: units, in: metal + system.filter { $0.flag == "-isystem" }.map(\.file), generated: generated)
            let omitted = Set((units + configuration).map { $0.resolvingSymlinksInPath() })
            let possible = (local + declared + nearby + candidates + textual).distinct(by: \.filePath).filter { !omitted.contains($0.resolvingSymlinksInPath()) }
            let remaining = (possible + generated.filter { $0.pathExtension != "metal" }).ordered
            let settings = try [client.appending(path: ".config/xcode/xcode.xcconfig")].filter { try $0.isFile }

            // --- [COMMANDS]

            let compiler = try context.tool(named: "MetalCompiler").url
            let constant = context.pluginWorkDirectoryURL.appending(component: "ShaderInterface.swift")
            let library = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
            let command = [library.filePath, client.filePath, target.name, digest.script.filePath, digest.executable.filePath] + digest.arguments
            let groups = [configuration, (units + produced).ordered, remaining, moduleFiles]
            let common = Set(digest.inputs.map(\.filePath))
            let inputs = (configuration + sources + possible + [map] + textureFiles + settings).filter { !common.contains($0.filePath) }.inputs + generated + [compiler]
            let overrides = environment.filter { name, _ in
                ["MTL_MATH_MODE", "MTL_MATH_FP32_FUNCTIONS", "MTL_OPTIMIZATION_LEVEL", "MTL_ENABLE_DEBUG_INFO", "CONFIGURATION", "METAL_AIR_CACHE_DIR", "CCHROOT", "XDG_CACHE_HOME"].contains(name)
            }
            try Task.checkCancellation()
            return [
                digest.command(target.name, writing: "let shaderInterfaceDigest: UInt64 = 0x@digest@", to: constant),
                .buildCommand(
                    displayName: "Compile \(target.name) Metal library", executable: compiler, arguments: command + ["--"] + options + groups.flatMap { ["--"] + $0.map(\.filePath) },
                    environment: digest.environment.merging(overrides, uniquingKeysWith: { _, value in value }), inputFiles: (digest.inputs + inputs).distinct(by: \.filePath), outputFiles: [library])
            ]
        }
        return try units.isEmpty && produced.isEmpty ? [] : build()
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(any Error) -> [Command] {
        try (target as? SwiftSourceModuleTarget).map { client in try NativeModules(context.package, for: client).commands(for: client, context: context) } ?? []
    }
}
