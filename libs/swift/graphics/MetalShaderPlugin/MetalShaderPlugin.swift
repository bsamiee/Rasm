internal import Foundation
internal import PackagePlugin
private import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    fileprivate var isShader: Bool { pathExtension == "metal" }
    fileprivate var isShaderInput: Bool { isShader || isHeader }
}

extension SwiftSourceModuleTarget { fileprivate var metal: URL { directoryURL.appending(component: "Metal", directoryHint: .isDirectory) } }

extension Target { fileprivate var shaderHeaders: URL? { (self as? ClangSourceModuleTarget)?.publicHeadersDirectoryURL ?? (self as? SystemLibraryTarget)?.directoryURL } }

extension NativeModules {
    fileprivate func commands(for target: SwiftSourceModuleTarget, context: PluginContext) throws(any Error) -> [Command] {
        let libraries = target.recursiveTargetDependencies.compactMap { $0 as? SwiftSourceModuleTarget }
        let inherited = libraries.filter { $0.compilationConditions.contains("METAL_SHADER_LIBRARY") }.flatMap(\.native).distinct(by: \.id)
        let supplied = Set(inherited.lazy.map(\.id))
        let owners = target.native.filter { !supplied.contains($0.id) }
        let sharedRoot = destination(root)
        lazy var packageRoots = dependencies.map { destination($0.directoryURL) }
        let generated = (target.pluginGeneratedSources + target.pluginGeneratedResources.ordered).filter(\.isShaderInput).distinct(by: \.location)
        let outputs = Set(generated.lazy.map(\.location))

        func discovery(in module: (any SourceModuleTarget)?) -> (URL) -> Bool {
            let resources = Set<FilePath>(module?.sourceFiles.compactMap { $0.type == .resource ? $0.url.location : nil } ?? [])
            return { file in (outputs.isEmpty || !outputs.contains(file.location)) && (resources.isEmpty || !file.parents.contains { resources.contains($0.location) }) }
        }

        func isSource(_ file: URL) throws(PluginError) -> Bool {
            switch try file.resolvedKind {
            case .regular: true
            case .directory: false
            default: throw PluginError.declaration(file, "shader input")
            }
        }

        func sources(_ dependency: any Target) throws(any Error) -> (module: NativeModule, physical: URL, files: [URL], owned: [URL], manifests: [URL], bases: [URL], published: URL?) {
            let module = try self.module(dependency)
            let directory = module.directory
            let physical = destination(directory)
            let file = directory.appending(component: "CMakeLists.txt")
            let build = try manifest(at: file)
            let broad = physical.isSystem || sharedRoot.lies(in: physical) || packageRoots.contains { $0.lies(in: physical) }
            let entries = try broad ? (module.clang?.sourceFiles.map(\.url) ?? []) + scopedFiles(in: [module.headers], skippingHidden: true) : files(in: directory, skippingHidden: true)
            let tree = entries.filter(discovery(in: module.clang))
            let nested = tree.filter { $0.lastPathComponent == file.lastPathComponent && $0.location != file.location }
            let boundaries = build == nil ? [] : nested.map { $0.deletingLastPathComponent() }
            let recursive = boundaries.isEmpty ? [] : build?.recursiveDirectories(matching: "*.metal") ?? []
            let listed = try (build?.paths() ?? []).filter { try $0.isShaderInput && !outputs.contains($0.location) && isSource($0) }
            let candidates = try tree.filter { try $0.isShaderInput && (!broad || isSource($0)) }
            let inventory = candidates + listed
            let owned =
                boundaries.isEmpty ? inventory : candidates.filter { item in !boundaries.contains(where: item.lies(in:)) || item.isShader && recursive.contains(where: item.lies(in:)) } + listed
            let manifests = nested + module.maps + (build == nil ? [] : [file])
            let published = build == nil || !physical.lies(in: sharedRoot) ? dependency.shaderHeaders : nil
            return (module, physical, inventory, owned, manifests, try build?.paths(bases: true) ?? [], published)
        }

        let linked = try owners.map(sources)
        let discovered = discovery(in: target)
        let own = try [target.metal].filter { try $0.kind != nil }
        let local = try own.filter(discovered).flatMap { try files(in: $0, skippingHidden: true) }.filter(discovered)
        let declared = try target.sourceFiles.compactMap { file -> URL? in try (file.type == .header || file.url.isShaderInput) && discovered(file.url) && isSource(file.url) ? file.url : nil }
        let shaders = declared.filter(\.isShader)
        let units = (([local] + linked.map(\.owned)).joined().filter(\.isShader) + shaders).ordered.distinct { destination($0).location }
        let produced = generated.filter(\.isShader)
        let kernels = produced.isEmpty ? units : (units + produced).ordered
        try Task.checkCancellation()

        func compile() throws(any Error) -> [Command] {
            let direct = owners + inherited
            let remaining = Set(visible.lazy.map(\.id)).subtracting(direct.lazy.map(\.id))
            let indirect = remaining.isEmpty ? [] : direct.flatMap(\.recursiveTargetDependencies).filter { remaining.contains($0.id) }.distinct(by: \.id)
            let native = try linked + (inherited + indirect).map(sources)
            let modules = native.map(\.module)
            let published = native.compactMap(\.published)
            let providers = try libraries.filter { try $0.metal.resolvedKind == .directory }
            let parents = (shaders + declared).map { $0.deletingLastPathComponent() }.distinct(by: \.location)
            let localRoots = own + generated.map { $0.deletingLastPathComponent() } + parents
            let shared = try sharedRoot.kind == .directory ? [root] : []
            let other = remaining.subtracting(indirect.lazy.map(\.id))
            let imports = other.isEmpty ? [] : providers.flatMap(\.native).filter { other.contains($0.id) }.distinct(by: \.id)
            let support = Set((imports + imports.flatMap(\.recursiveTargetDependencies)).map(\.id))
            let exposed = visible.filter { other.contains($0.id) && support.contains($0.id) }
            let search = modules.flatMap(\.search) + native.flatMap(\.bases) + shared + exposed.compactMap(\.shaderHeaders)
            let headers = (published + search).distinct(by: \.location)
            let metal = (localRoots + published + providers.map(\.metal) + search).distinct(by: \.location)
            let system = try modules.flatMap { try $0.options() }.filter { $0.flag != "-include" }
            let options = (metal.map { "-I\($0.filePath)" } + system.map { $0.flag + $0.file.filePath } + modules.flatMap(\.definitions)).distinct(by: \.self)

            let unselected = Set(exposed.map { destination($0.directoryURL).location })
            let extra = headers.filter { directory in
                let physical = destination(directory)
                return !unselected.contains(physical.location) && !native.contains { directory.lies(in: $0.module.directory) && physical.lies(in: $0.physical) }
            }
            let candidates = try native.flatMap(\.files) + scopedFiles(in: extra, skippingHidden: true).filter(\.isShaderInput)
            let seeds = native.flatMap { source in
                let omitted = Set(source.module.excluded.map { destination($0).location })
                return source.owned.lazy.filter { $0.pathExtension == "h" }.map(destination).filter { !omitted.contains($0.location) }
            }.ordered
            let reached = try includes(from: seeds, in: headers, generated: generated)
            let declarations = candidates.filter(\.isHeader) + reached
            let client = destination(context.package.directoryURL)
            let locations = Set([checkout] + native.map(\.physical) + declarations.map { destination($0).deletingLastPathComponent() }).filter { !$0.isSystem }
            let base = client.parents.first { directory in locations.allSatisfy { $0.lies(in: directory) } } ?? client
            let digest = try InterfaceDigest(self, root: base, search: headers, headers: seeds, reading: declarations + native.flatMap(\.manifests))

            let policy = ".config/metal.cfg"
            let preferred = client.appending(path: policy)
            let configuration = try [preferred.kind == nil ? checkout.appending(path: policy) : preferred] + local.filter { $0.pathExtension == "cfg" }.ordered
            let textures = checkout.appending(path: ".config/metal-textures", directoryHint: .isDirectory)
            let textureFiles = try files(in: textures, skippingHidden: true).ordered
            let map = textures.appending(component: "module.modulemap")
            let manifest = destination(map).location
            let moduleFiles = [map] + textureFiles.filter { destination($0).location != manifest }
            let nearby =
                try scopedFiles(in: parents, skippingHidden: true).filter(discovered)
                + providers.flatMap { provider in try scopedFiles(in: [provider.metal], skippingHidden: true).filter(discovery(in: provider)) }
            let textual = try includes(from: units, in: metal, options: system, generated: generated)
            let inventory = [local, declared, nearby.filter(\.isShaderInput), candidates, textual]
            let omitted = Set((units + configuration).map(\.location))
            let possible = inventory.joined().filter { !omitted.contains($0.location) }
            let headerFiles = (possible + generated.filter { !$0.isShader }).ordered
            let override = environment["XCODE_XCCONFIG_FILE"].map { URL(filePath: $0, directoryHint: .notDirectory, relativeTo: client).absoluteURL }
            let settings = try [client.appending(path: ".config/xcode/xcode.xcconfig"), override].compactMap(\.self).distinct(by: \.location).filter { try $0.isFile }

            let compiler = try context.tool(named: "MetalCompiler").url
            let constant = context.pluginWorkDirectoryURL.appending(component: "ShaderInterface.swift")
            let library = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
            let command = [library.filePath, client.filePath, target.name, digest.script.filePath, digest.executable.filePath] + digest.arguments
            let groups = [command, options] + [configuration, kernels, headerFiles, moduleFiles].map { $0.map(\.filePath) }
            let reading = inputs(Array((inventory + [digest.inputs, configuration, [map], textureFiles, settings]).joined()))
            let overrides = compilerEnvironment(including: [
                "MTL_MATH_MODE", "MTL_MATH_FP32_FUNCTIONS", "MTL_OPTIMIZATION_LEVEL", "MTL_ENABLE_DEBUG_INFO", "CONFIGURATION", "METAL_AIR_CACHE_DIR", "CCHROOT", "XDG_CACHE_HOME"
            ])
            try Task.checkCancellation()
            return [
                digest.command(target.name, writing: "nonisolated let shaderInterfaceDigest: UInt64 = 0x@digest@", to: constant),
                .buildCommand(
                    displayName: "Compile \(target.name) Metal library", executable: compiler, arguments: Array(groups.joined(separator: ["--"])),
                    environment: digest.environment.merging(overrides, uniquingKeysWith: { _, value in value }), inputFiles: reading + generated + [compiler], outputFiles: [library])
            ]
        }

        return try kernels.isEmpty ? [] : compile()
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(any Error) -> [Command] {
        try (target as? SwiftSourceModuleTarget).map { client in try NativeModules(context.package, for: client).commands(for: client, context: context) } ?? []
    }
}
