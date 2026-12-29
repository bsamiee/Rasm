internal import Foundation
internal import PackagePlugin

// --- [VALUES] --------------------------------------------------------------------------

private let interfaceConstant = "shaderInterfaceDigest"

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

    fileprivate func shaderInputs() throws(ShaderPluginError) -> (files: [URL], search: [URL]) {
        let base = URL(filePath: directoryURL.filePath, directoryHint: .isDirectory).canonical
        let files = try base.regularFiles()
        let manifest = cmakeManifest.canonical
        let manifests = files.filter { $0.lastPathComponent == manifest.lastPathComponent }
        return try manifests.first { $0.filePath == manifest.filePath }.map { file throws(ShaderPluginError) in
            let text = try file.reading { try String(contentsOf: file, encoding: .utf8) }
            let scopes = Set(["INTERFACE", "PRIVATE", "PUBLIC"])
            let keywords = scopes.union([")", "BASE_DIRS", "FILE_SET", "FILES", "TYPE"])
            let tokens = text.matches(of: /(?:#\[\[[\s\S]*?\]\]|#[^\n\r]*)|"((?:\\.|[^"\\])*)"|([()])|([^\s()#"]+)/).compactMap { match -> (word: String, quoted: Bool)? in
                switch (match.output.1, match.output.2, match.output.3) {
                case (let quoted?, _, _): (String(quoted).replacing(/\\(.)/) { escaped in String(escaped.output.1) }, true)
                case (_, let word?, _), (_, _, let word?): (String(word), false)
                default: nil
                }
            }
            func literals(after keyword: String, exported: Bool = false) -> [String] {
                tokens.indices.filter { index in
                    !tokens[index].quoted && tokens[index].word == keyword && (!exported || tokens[..<index].last { !$0.quoted && scopes.contains($0.word) }?.word != "PRIVATE")
                }.flatMap { index in
                    tokens[(index + 1)...].prefix { $0.quoted || !keywords.contains($0.word) }.compactMap { $0.word.contains("$") ? nil : $0.word }
                }
            }
            let search = literals(after: "BASE_DIRS", exported: true).uniqued(on: \.self).map { URL(filePath: $0, directoryHint: .isDirectory, relativeTo: base).absoluteURL.canonical }.filter(\.isDirectory)
            let nested = manifests.filter { $0 != file }.map { $0.deletingLastPathComponent().pathComponents }
            switch nested {
            case []: return (files, search)
            default:
                let listed = Set(literals(after: "FILES").map { base.appending(path: $0).standardizedFileURL.filePath })
                let recursive = literals(after: "GLOB_RECURSE").contains("*.metal")
                let owned = files.filter { entry in (recursive && entry.isMetalSource) || !nested.contains { entry.pathComponents.starts(with: $0) } || listed.contains(entry.filePath) }
                return (owned, search)
            }
        } ?? (files, [])
    }
}

extension SourceModuleTarget {
    fileprivate func holdsShaderLibrary() throws(ShaderPluginError) -> Bool {
        let offered = metalDirectory.isDirectory ? [] : directTargets.filter(\.isNative)
        let kernels = try offered.map { native throws(ShaderPluginError) in try native.shaderInputs().files }.flatMap(\.self).filter(\.isMetalSource)
        let sources = kernels.isEmpty ? [] : sourceFiles.filter { $0.type == .source }.map(\.url)
        let texts = try sources.map { file throws(ShaderPluginError) in try file.reading { try String(contentsOf: file, encoding: .utf8) } }
        return metalDirectory.isDirectory || texts.contains { $0.contains(interfaceConstant) }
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
    fileprivate var canonical: URL { resolvingSymlinksInPath().standardizedFileURL }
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

    fileprivate func regularFiles() throws(ShaderPluginError) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        return switch try reading({ try resolvingSymlinksInPath().resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType }) {
        case .regular: [self]
        case .directory:
            try reading { try FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) }.map { entry throws(ShaderPluginError) -> [URL] in
                let kind = try entry.reading { try entry.resourceValues(forKeys: Set(keys)) }
                return switch (kind.isRegularFile, kind.isDirectory, kind.isSymbolicLink) {
                case (true?, _, _): [entry]
                case (_, true?, _): try entry.regularFiles()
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
        let localDirectories = [target.metalDirectory.canonical].filter(\.isDirectory)
        let local = try localDirectories.first.map { directory throws(ShaderPluginError) in try directory.regularFiles() } ?? []
        let module = target.sourceModule
        let declared = module?.sourceFiles.filter { $0.type != .resource } ?? []
        let generatedSources = module?.pluginGeneratedSources ?? []
        let declaredShaders = try declared.map(\.url).filter(\.isMetalSource).filter { url throws(ShaderPluginError) in try url.isRegularFile }
        let generatedShaders = generatedSources.filter(\.isMetalSource)
        let importedMetal = try target.recursiveTargetDependencies.compactMap(\.sourceModule).filter { !$0.isNative }.filter { module throws(ShaderPluginError) in try module.holdsShaderLibrary() }
        let inherited = importedMetal.flatMap(\.directTargets).filter(\.isNative)
        let provided = Set(inherited.lazy.map(\.id))
        let linked = target.directTargets.filter { $0.isNative && !provided.contains($0.id) }
        let native = linked + inherited
        let modules = ([target] + native + native.flatMap(\.recursiveTargetDependencies)).uniqued(on: \.id)
        let roots = modules.filter(\.isNative)
        let owned = Set(linked.lazy.map(\.id))
        let inputs = try roots.map { root throws(ShaderPluginError) in try root.shaderInputs() }
        let nativeFiles = zip(roots, inputs).filter { owned.contains($0.0.id) }.flatMap(\.1.files)
        let kernels = Set((local + nativeFiles + declaredShaders + generatedShaders).lazy.filter(\.isMetalSource).map(\.canonical))
        return try kernels.first.map { _ throws(ShaderPluginError) -> [Command] in
            let generatedHeaders = (generatedSources + (module?.pluginGeneratedResources ?? [])).filter(\.isHeaderSource)
            let declaredHeaders = try declared.filter { $0.type == .header || $0.url.isHeaderSource }.map(\.url).filter { url throws(ShaderPluginError) in try url.isRegularFile }
            let clangModules = modules.compactMap { $0 as? ClangSourceModuleTarget }
            let clangSearch = clangModules.flatMap { clang in
                let base = URL(filePath: clang.directoryURL.filePath, directoryHint: .isDirectory)
                return clang.headerSearchPaths.map { path in URL(filePath: path, directoryHint: .isDirectory, relativeTo: base).absoluteURL }
            }
            let directory = context.package.directoryURL.canonical
            let tools = URL(filePath: #filePath, directoryHint: .notDirectory).appending(path: "../../../../..", directoryHint: .isDirectory).canonical
            let includeRoot = tools.appending(path: "libs/cpp", directoryHint: .isDirectory).canonical
            let digestRoot = zip(directory.pathComponents, tools.pathComponents).prefix { own, lent in own == lent }.dropFirst().reduce(URL(filePath: "/", directoryHint: .isDirectory)) {
                folder, step in folder.appending(component: step.0, directoryHint: .isDirectory)
            }
            let search = clangSearch + inputs.flatMap(\.search) + [includeRoot].filter(\.isDirectory)
            let inputDirectories = localDirectories + (generatedShaders + generatedHeaders).map { $0.deletingLastPathComponent() }
            let headerDirectories = declaredShaders.map { $0.deletingLastPathComponent() } + modules.compactMap(\.publicHeaderDirectory) + importedMetal.map(\.metalDirectory).filter(\.isDirectory)
            let includes = (inputDirectories + headerDirectories + search).map(\.canonical).uniqued(on: \.filePath)
            let covered = (inputDirectories + roots.map(\.directoryURL)).map(\.canonical.pathComponents)
            let remaining = includes.filter { directory in
                let path = directory.pathComponents
                return path != includeRoot.pathComponents && !covered.contains { path.starts(with: $0) } && directory.isDirectory
            }
            let included = try remaining.filter { directory in !remaining.contains { parent in parent != directory && directory.pathComponents.starts(with: parent.pathComponents) } }.map {
                directory throws(ShaderPluginError) in try directory.regularFiles()
            }.flatMap(\.self)

            let textures = [tools.appending(path: ".config/metal-textures/module.modulemap"), tools.appending(path: ".config/metal-textures/textures.h")]
            let output = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
            let metalConfiguration = [[directory, tools].map { root in root.appending(path: ".config/metal.cfg") }.first(where: \.exists)].compactMap(\.self)
            let configuration = (metalConfiguration + [tools.appending(path: "libs/swift/graphics/MetalCompiler/MetalCompiler.swift")].filter(\.exists)).map(\.canonical)
            let buildInputs = ([directory.appending(path: ".config/xcode/xcode.xcconfig")] + roots.map(\.cmakeManifest)).filter(\.exists)
            let includeOptions = includes.map { "-I\($0.filePath)" }
            let definitions = clangModules.flatMap(\.preprocessorDefinitions).map { "-D\($0)" }
            let packageOptions = modules.compactMap { $0 as? SystemLibraryTarget }.flatMap(\.metalSearchOptions) + definitions
            let options = metalConfiguration.flatMap { ["--config", $0.filePath] } + (includeOptions + packageOptions).uniqued(on: \.self)
            let byPath = KeyPathComparator(\URL.filePath, comparator: String.StandardComparator.lexical)
            let sources = kernels.sorted(using: byPath)
            let nativeInputs = inputs.flatMap(\.files)
            let shared = (nativeInputs + included).filter { $0.isHeaderSource || $0.isMetalSource }
            let headers = Set((local + shared + declaredHeaders + generatedHeaders).lazy.map(\.canonical)).subtracting(kernels).subtracting(configuration).sorted(using: byPath)
            let interface = Set(nativeInputs.lazy.filter { $0.pathExtension == "h" }.map(\.canonical)).sorted(using: byPath)
            let script = tools.appending(path: ".config/cmake/digest.cmake")
            let constant = context.pluginWorkDirectoryURL.appending(component: "ShaderInterface.swift")
            let stamp = context.pluginWorkDirectoryURL.appending(component: "layout.metal")
            let partitions = [configuration, sources + [stamp], headers, textures].flatMap { ["--"] + $0.map(\.filePath) }
            let compiler = try Result { try context.tool(named: "MetalCompiler") }.mapError(ShaderPluginError.tool).get()
            let digest = [
                "-Dinterface_root:PATH=\(digestRoot.filePath)", "-Dinterface_include:PATH=\(includeRoot.filePath)", "-Dinterface_headers:STRING=\(interface.map(\.filePath).joined(separator: ";"))"
            ]
            let stated = ["-Dinterface_output:STRING=\(constant.filePath)", "-Dinterface_content:STRING=let \(interfaceConstant): UInt64 = 0x@digest@", "-P", script.filePath]
            let marked = digest + ["-Dinterface_output:STRING=\(stamp.filePath)", "-Dinterface_content:STRING=[[visible]] void layout_@digest@() {}", "-P", script.filePath]
            let marking = marked.indices.map { "\"$\($0 + 1)\"" }.joined(separator: " ")
            let compile = ["-c", "cmake \(marking) && shift \(marked.count) && exec \"$@\"", "sh"] + marked + [compiler.url.filePath, output.filePath, directory.filePath]
            return [
                .buildCommand(
                    displayName: "Generate \(target.name) shader interface", executable: URL(filePath: "/usr/bin/env"), arguments: ["cmake"] + digest + stated, inputFiles: interface + [script],
                    outputFiles: [constant]),
                .buildCommand(
                    displayName: "Compile \(target.name) Metal library", executable: URL(filePath: "/bin/sh"), arguments: compile + options + partitions,
                    inputFiles: configuration + buildInputs + sources + headers + textures + [script, compiler.url], outputFiles: [output])
            ]
        } ?? []
    }
}
