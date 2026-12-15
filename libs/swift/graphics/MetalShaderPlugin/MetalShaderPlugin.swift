internal import Foundation
internal import PackagePlugin

// --- [ERRORS] --------------------------------------------------------------------------

enum ShaderPluginError: Error, CustomStringConvertible {
    case file(URL, CocoaError)
    case tool(PluginContextError)

    var description: String {
        switch self {
        case .file(let url, let error): "\(url.filePath): \(error.localizedDescription)"
        case .tool(let error): String(describing: error)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@main struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(ShaderPluginError) -> [Command] {
        let localDirectories = [target.metalDirectory].filter(\.isDirectory)
        let local = try localDirectories.map { directory throws(ShaderPluginError) in try directory.regularFiles() }.flatMap(\.self)
        let module = target.sourceModule
        let declared = module?.sourceFiles.filter { $0.type != .resource } ?? []
        let generatedSources = module?.pluginGeneratedSources ?? []
        let declaredShaders = try declared.map(\.url).filter(\.isMetalSource).filter { url throws(ShaderPluginError) in try url.isRegularFile }
        let generatedShaders = generatedSources.filter(\.isMetalSource)
        let linked = try target.directTargets.filter(\.isNative).map { native throws(ShaderPluginError) in try native.directoryURL.regularFiles() }.flatMap(\.self).filter(\.isMetalSource)
        let kernels = Set(local.filter(\.isMetalSource) + linked + declaredShaders + generatedShaders)
        let shaders: [Command] =
            switch kernels.isEmpty {
            case true: []
            case false:
                try buildCommands(
                    context: context, target: target, localDirectories: localDirectories, local: local, declared: declared, generatedSources: generatedSources, declaredShaders: declaredShaders,
                    generatedShaders: generatedShaders, kernels: kernels)
            }
        return try shaders
            + target.directTargets.compactMap { $0 as? SystemLibraryTarget }.map { native throws(ShaderPluginError) in try native.interfaceDigestCommands(context: context) }.flatMap(\.self)
    }

    private func buildCommands(
        context: PluginContext, target: any Target, localDirectories: [URL], local: [URL], declared: [File], generatedSources: [URL], declaredShaders: [URL], generatedShaders: [URL], kernels: Set<URL>
    ) throws(ShaderPluginError) -> [Command] {
        let module = target.sourceModule
        let generatedHeaders = (generatedSources + (module?.pluginGeneratedResources ?? [])).filter(\.isHeaderSource)
        let declaredHeaders = try declared.filter { $0.type == .header || $0.url.isHeaderSource }.map(\.url).filter { url throws(ShaderPluginError) in try url.isRegularFile }
        let importedMetal = target.recursiveTargetDependencies.compactMap { $0 as? SwiftSourceModuleTarget }.filter(\.metalDirectory.isDirectory)
        let native = (target.directTargets + importedMetal.flatMap(\.directTargets)).filter(\.isNative)
        let modules = ([target] + native + native.flatMap(\.recursiveTargetDependencies)).uniqued(on: \.id)
        let clangSearch = modules.compactMap { $0 as? ClangSourceModuleTarget }.flatMap { clang in
            let base = URL(filePath: clang.directoryURL.filePath, directoryHint: .isDirectory)
            return clang.headerSearchPaths.map { path in URL(filePath: path, directoryHint: .isDirectory, relativeTo: base).absoluteURL.standardizedFileURL }
        }
        let cmakeSearch = try modules.filter(\.isNative).map { native throws(ShaderPluginError) in try native.cmakeBaseDirectories() }.flatMap(\.self)
        let search = clangSearch + cmakeSearch
        let inputDirectories = localDirectories + (generatedShaders + generatedHeaders).map { $0.deletingLastPathComponent() }
        let headerDirectories = declaredShaders.map { $0.deletingLastPathComponent() } + modules.compactMap(\.publicHeaderDirectory) + importedMetal.map(\.metalDirectory)
        let includes = (inputDirectories + headerDirectories + search).uniqued(on: \.filePath)
        let localRoots = Set(inputDirectories.map(\.filePath))
        let headerRoots = Set(headerDirectories.map(\.filePath))
        let included = try includes.filter { $0.isDirectory && !localRoots.contains($0.filePath) }.map { directory throws(ShaderPluginError) in
            try directory.regularFiles(recursive: headerRoots.contains(directory.filePath) || !headerDirectories.contains { $0.pathComponents.starts(with: directory.pathComponents) })
        }.flatMap(\.self)

        let output = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
        let directory = context.package.directoryURL
        let configuration = [directory.appending(path: ".config/metal.cfg")].filter(\.exists)
        let includeOptions = includes.map { "-I\($0.filePath)" }
        let packageOptions = modules.compactMap { $0 as? SystemLibraryTarget }.flatMap(\.compilerFlags).filter { $0.count > 2 && ($0.hasPrefix("-I") || $0.hasPrefix("-F")) }
        let options = configuration.flatMap { ["--config", $0.filePath] } + (includeOptions + packageOptions).uniqued(on: \.self)
        let sources = kernels.sorted { lhs, rhs in lhs.filePath < rhs.filePath }
        let headers = Set(local + included + declaredHeaders + generatedHeaders).subtracting(kernels).subtracting(configuration).sorted { lhs, rhs in lhs.filePath < rhs.filePath }
        let partitions = [configuration, sources, headers].flatMap { ["--"] + $0.map(\.filePath) }
        let compiler = try Result { try context.tool(named: "MetalCompiler") }.mapError { error in ShaderPluginError.tool(error as? PluginContextError ?? .toolNotFound(name: "MetalCompiler")) }.get()
        return [
            .buildCommand(
                displayName: "Compile \(target.name) Metal library", executable: compiler.url, arguments: [output.filePath, directory.filePath] + options + partitions,
                inputFiles: configuration + sources + headers, outputFiles: [output])
        ]
    }
}

// --- [PROPERTIES] ----------------------------------------------------------------------

extension Target {
    fileprivate var metalDirectory: URL { directoryURL.appending(component: "Metal", directoryHint: .isDirectory) }
    fileprivate var isNative: Bool { self is ClangSourceModuleTarget || self is SystemLibraryTarget }

    fileprivate var directTargets: [any Target] {
        dependencies.flatMap { dependency -> [any Target] in
            switch dependency {
            case .target(let target): [target]
            case .product(let product): product.targets
            @unknown default: []
            }
        }
    }

    fileprivate var publicHeaderDirectory: URL? {
        switch self {
        case let module as ClangSourceModuleTarget: module.publicHeadersDirectoryURL
        case let module as SystemLibraryTarget: module.directoryURL
        default: nil
        }
    }

    fileprivate func cmakeBaseDirectories() throws(ShaderPluginError) -> [URL] {
        let manifest = directoryURL.appending(component: "CMakeLists.txt")
        return switch manifest.exists {
        case false: []
        case true:
            try { () throws(ShaderPluginError) in
                let text = try manifest.reading { try String(contentsOf: manifest, encoding: .utf8) }
                let base = URL(filePath: directoryURL.filePath, directoryHint: .isDirectory)
                return text.matches(of: /\bBASE_DIRS\s+([^\s)]+)/).map { match in
                    let token = String(match.output.1).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    return URL(filePath: token, directoryHint: .isDirectory, relativeTo: base).absoluteURL.standardizedFileURL
                }.filter(\.isDirectory)
            }()
        }
    }
}

extension SystemLibraryTarget {
    fileprivate func interfaceDigestCommands(context: PluginContext) throws(ShaderPluginError) -> [Command] {
        let files = try directoryURL.regularFiles(recursive: false)
        let headers = files.filter { $0.pathExtension == "h" }.sorted { lhs, rhs in lhs.filePath < rhs.filePath }
        let compiled = files.contains { ["c", "cc", "cpp", "cxx", "m", "mm"].contains($0.pathExtension) }
        let script = context.package.directoryURL.appending(path: ".config/cmake/digest.cmake")
        let output = context.pluginWorkDirectoryURL.appending(component: "\(name)Interface.swift")
        return switch try compiled && !headers.isEmpty ? cmakeBaseDirectories().first : nil {
        case let root?:
            [
                .buildCommand(
                    displayName: "Generate \(name) interface digest", executable: URL(filePath: "/usr/bin/env"),
                    arguments: [
                        "cmake", "-Dinterface_root:PATH=\(root.filePath)", "-Dinterface_headers:STRING=\(headers.map(\.filePath).joined(separator: ";"))",
                        "-Dinterface_output:FILEPATH=\(output.filePath)", "-Dinterface_content:STRING=let \(name.prefix(1).lowercased())\(name.dropFirst())InterfaceDigest: UInt64 = 0x@digest@", "-P",
                        script.filePath
                    ], inputFiles: headers + [script], outputFiles: [output])
            ]
        case nil: []
        }
    }
}

extension Array {
    fileprivate func uniqued<Key: Hashable>(on key: (Element) -> Key) -> [Element] {
        let keys = map(key)
        return zip(keys.indices, self).filter { index, _ in keys.firstIndex(of: keys[index]) == index }.map(\.1)
    }
}

extension URL {
    fileprivate var filePath: String { path(percentEncoded: false) }
    fileprivate var exists: Bool { FileManager.default.fileExists(atPath: filePath) }
    fileprivate var isMetalSource: Bool { pathExtension == "metal" }
    fileprivate var isHeaderSource: Bool { ["", "h", "hh", "hpp", "hxx", "h++", "hp", "H", "def", "inc", "inl", "ipp", "tpp"].contains(pathExtension) }

    fileprivate var isDirectory: Bool {
        switch exists {
        case false: false
        case true:
            switch Result(catching: { try resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }) {
            case .success(let flag): flag
            case .failure: false
            }
        }
    }

    fileprivate var isRegularFile: Bool { get throws(ShaderPluginError) { try reading { try resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true } } }

    fileprivate func reading<Value>(_ body: () throws(any Error) -> Value) throws(ShaderPluginError) -> Value {
        do { return try body() } catch { throw .file(self, error as? CocoaError ?? CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: self, NSUnderlyingErrorKey: error])) }
    }

    fileprivate func regularFiles(recursive: Bool = true) throws(ShaderPluginError) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        return switch try reading({ try resolvingSymlinksInPath().resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType }) {
        case .regular: [self]
        case .directory:
            try reading { try FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) }.map { entry throws(ShaderPluginError) -> [URL] in
                let kind = try entry.reading { try entry.resourceValues(forKeys: Set(keys)) }
                return switch (kind.isRegularFile, kind.isDirectory, kind.isSymbolicLink) {
                case (true?, _, _): [entry]
                case (_, true?, _) where recursive: try entry.regularFiles(recursive: true)
                case (_, _, true?): try entry.isRegularFile ? [entry] : []
                default: []
                }
            }.flatMap(\.self)
        default: []
        }
    }
}
