internal import Foundation
internal import PackagePlugin

// --- [TYPES] ---------------------------------------------------------------------------

enum ShaderPluginError: Error, CustomStringConvertible {
    case file(URL, any Error)
    case tool(any Error)

    var description: String {
        switch self {
        case .file(let url, let error): "\(url.filePath): \(error.localizedDescription)"
        case .tool(let error): String(describing: error)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Target {
    fileprivate var cmakeManifest: URL { directoryURL.appending(component: "CMakeLists.txt") }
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
        let manifest = cmakeManifest
        let content: String? =
            switch Result(catching: { try String(contentsOf: manifest, encoding: .utf8) }) {
            case .success(let text): text
            case .failure(let error as CocoaError) where error.code == .fileReadNoSuchFile: nil
            case .failure(let error): throw .file(manifest, error)
            }
        return content.map { text in
            let base = URL(filePath: directoryURL.filePath, directoryHint: .isDirectory)
            let keywords = Set(["BASE_DIRS", "FILE_SET", "FILES", "INTERFACE", "PRIVATE", "PUBLIC", "TYPE"])
            let tokens = text.matches(of: /(?:#\[\[[\s\S]*?\]\]|#[^\n\r]*)|"((?:\\.|[^"\\])*)"|([()])|([^\s()#"]+)/).compactMap { match -> (word: String, quoted: Bool)? in
                switch (match.output.1, match.output.2, match.output.3) {
                case (let quoted?, _, _): (String(quoted).replacing(/\\(.)/) { escaped in String(escaped.output.1) }, true)
                case (_, let paren?, _): (String(paren), false)
                case (_, _, let bare?): (String(bare), false)
                default: nil
                }
            }
            let initial: (collecting: Bool, values: [String]) = (false, [])
            let paths = tokens.reduce(into: initial) { state, token in
                switch (token.quoted, token.word, state.collecting) {
                case (false, "BASE_DIRS", _): state.collecting = true
                case (false, ")", _): state.collecting = false
                case (false, let word, _) where keywords.contains(word): state.collecting = false
                case (_, let path, true) where !path.contains("$"): state.values.append(path)
                default: ()
                }
            }.values
            return paths.map { token in URL(filePath: token, directoryHint: .isDirectory, relativeTo: base).absoluteURL.standardizedFileURL }.filter(\.isDirectory)
        } ?? []
    }
}

extension SystemLibraryTarget {
    fileprivate var metalSearchOptions: [String] {
        let flags = compilerFlags
        return flags.enumerated().compactMap { index, flag in
            switch flag {
            case "-I", "-F", "-isystem": flags.dropFirst(index + 1).first.map { path in (flag == "-F" ? "-F" : "-isystem") + path }
            case let joined where joined.hasPrefix("-I"): "-isystem" + joined.dropFirst(2)
            case let joined where joined.hasPrefix("-F") || joined.hasPrefix("-isystem"): joined
            default: nil
            }
        }
    }
}

extension Array {
    fileprivate func uniqued<Key: Hashable>(on key: (Element) -> Key) -> [Element] {
        let firstIndices = Dictionary(enumerated().map { index, element in (key(element), index) }, uniquingKeysWith: Swift.min)
        return firstIndices.values.sorted().map { self[$0] }
    }
}

extension URL {
    fileprivate var filePath: String { path(percentEncoded: false) }
    fileprivate var exists: Bool { FileManager.default.fileExists(atPath: filePath) }
    fileprivate var isMetalSource: Bool { pathExtension == "metal" }
    fileprivate var isHeaderSource: Bool { ["", "h", "hh", "hpp", "hxx", "h++", "hp", "H", "def", "inc", "inl", "ipp", "tpp"].contains(pathExtension) }

    fileprivate var isDirectory: Bool {
        var directory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: filePath, isDirectory: &directory) && directory.boolValue
    }

    fileprivate var isRegularFile: Bool { get throws(ShaderPluginError) { try reading { try resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true } } }

    fileprivate func reading<Value>(_ body: () throws(any Error) -> Value) throws(ShaderPluginError) -> Value {
        try Result(catching: body).mapError { error in ShaderPluginError.file(self, error) }.get()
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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(ShaderPluginError) -> [Command] {
        let localDirectories = [target.metalDirectory].filter(\.isDirectory)
        let local = try localDirectories.first.map { directory throws(ShaderPluginError) in try directory.regularFiles() } ?? []
        let module = target.sourceModule
        let declared = module?.sourceFiles.filter { $0.type != .resource } ?? []
        let generatedSources = module?.pluginGeneratedSources ?? []
        let declaredShaders = try declared.map(\.url).filter(\.isMetalSource).filter { url throws(ShaderPluginError) in try url.isRegularFile }
        let generatedShaders = generatedSources.filter(\.isMetalSource)
        let importedMetal = target.recursiveTargetDependencies.compactMap(\.sourceModule).filter { !$0.isNative && $0.metalDirectory.isDirectory }
        let inherited = importedMetal.flatMap(\.directTargets).filter(\.isNative)
        let provided = Set(inherited.map(\.id))
        let linked = target.directTargets.filter { $0.isNative && !provided.contains($0.id) }
        let nativeFiles = try linked.map { native throws(ShaderPluginError) in try native.directoryURL.regularFiles() }.flatMap(\.self)
        let kernels = Set((local + nativeFiles + declaredShaders + generatedShaders).lazy.filter(\.isMetalSource).map(\.standardizedFileURL))
        return try kernels.first.map { _ throws(ShaderPluginError) -> [Command] in
            let generatedHeaders = (generatedSources + (module?.pluginGeneratedResources ?? [])).filter(\.isHeaderSource)
            let declaredHeaders = try declared.filter { $0.type == .header || $0.url.isHeaderSource }.map(\.url).filter { url throws(ShaderPluginError) in try url.isRegularFile }
            let native = linked + inherited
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
            let localRoots = Set(inputDirectories.map(\.standardizedFileURL.filePath))
            let linkedRoots = linked.map(\.directoryURL.standardizedFileURL.pathComponents)
            let headerRoots = Set(headerDirectories.map(\.standardizedFileURL.filePath))
            let included = try includes.filter { directory in
                let standardized = directory.standardizedFileURL
                return directory.isDirectory && !localRoots.contains(standardized.filePath) && !linkedRoots.contains { standardized.pathComponents.starts(with: $0) }
            }.map { directory throws(ShaderPluginError) in
                let standardized = directory.standardizedFileURL
                let recurse = headerRoots.contains(standardized.filePath) || !headerDirectories.contains { $0.standardizedFileURL.pathComponents.starts(with: standardized.pathComponents) }
                return try directory.regularFiles(recursive: recurse)
            }.flatMap(\.self).filter(\.isHeaderSource)

            let directory = context.package.directoryURL
            let output = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
            let metalConfiguration = [directory.appending(path: ".config/metal.cfg")].filter(\.exists)
            let buildConfiguration = [directory.appending(path: ".config/xcode/xcode.xcconfig")] + modules.filter(\.isNative).map(\.cmakeManifest)
            let configuration = (metalConfiguration + buildConfiguration.filter(\.exists)).map(\.standardizedFileURL).uniqued(on: \.filePath)
            let includeOptions = includes.map { "-I\($0.filePath)" }
            let definitions = modules.compactMap { $0 as? ClangSourceModuleTarget }.flatMap(\.preprocessorDefinitions).map { "-D\($0)" }
            let packageOptions = modules.compactMap { $0 as? SystemLibraryTarget }.flatMap(\.metalSearchOptions) + definitions
            let options = metalConfiguration.flatMap { ["--config", $0.filePath] } + (includeOptions + packageOptions).uniqued(on: \.self)
            let sources = kernels.sorted { lhs, rhs in lhs.filePath < rhs.filePath }
            let nativeHeaders = nativeFiles.filter(\.isHeaderSource)
            let headers = Set((local + nativeHeaders + included + declaredHeaders + generatedHeaders).map(\.standardizedFileURL)).subtracting(kernels).subtracting(configuration).sorted { lhs, rhs in
                lhs.filePath < rhs.filePath
            }
            let shared = try modules.filter(\.isNative).map { native throws(ShaderPluginError) in try native.directoryURL.regularFiles() }.flatMap(\.self).filter { $0.pathExtension == "h" }
            let interface = Set(shared.map(\.standardizedFileURL)).sorted { lhs, rhs in lhs.filePath < rhs.filePath }
            let script = URL(filePath: #filePath, directoryHint: .notDirectory).appending(path: "../../../../../.config/cmake/digest.cmake").standardizedFileURL
            let constant = context.pluginWorkDirectoryURL.appending(component: "ShaderInterface.swift")
            let stamp = context.pluginWorkDirectoryURL.appending(component: "layout.metal")
            let partitions = [configuration, sources + [stamp], headers].flatMap { ["--"] + $0.map(\.filePath) }
            let compiler = try Result { try context.tool(named: "MetalCompiler") }.mapError(ShaderPluginError.tool).get()
            let digest = { (output: URL, content: String) in
                [
                    "-Dinterface_root:PATH=\(directory.filePath)", "-Dinterface_headers:STRING=\(interface.map(\.filePath).joined(separator: ";"))", "-Dinterface_output:STRING=\(output.filePath)",
                    "-Dinterface_content:STRING=\(content)", "-P", script.filePath
                ]
            }
            let compile = ["-c", #"cmake "$1" "$2" "$3" "$4" "$5" "$6" && shift 6 && exec "$@""#, "sh"] + digest(stamp, "[[visible]] void layout_@digest@() {}") + [compiler.url.filePath]
            return [
                .buildCommand(
                    displayName: "Generate \(target.name) shader interface digest", executable: URL(filePath: "/usr/bin/env"),
                    arguments: ["cmake"] + digest(constant, "let shaderInterfaceDigest: UInt64 = 0x@digest@"), inputFiles: interface + [script], outputFiles: [constant]),
                .buildCommand(
                    displayName: "Compile \(target.name) Metal library", executable: URL(filePath: "/bin/sh"), arguments: compile + [output.filePath, directory.filePath] + options + partitions,
                    inputFiles: configuration + sources + headers + interface + [script, compiler.url], outputFiles: [output])
            ]
        } ?? []
    }
}
