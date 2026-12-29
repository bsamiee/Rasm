internal import Foundation
internal import PackagePlugin

// --- [VALUES] --------------------------------------------------------------------------

private let interfaceConstant = "shaderInterfaceDigest"

// --- [TYPES] ---------------------------------------------------------------------------

private enum ShaderPluginError: Error, CustomStringConvertible {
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

    fileprivate var nativeDependencies: [any Target] {
        dependencies.flatMap { dependency -> [any Target] in
            switch dependency {
            case .target(let target): [target]
            case .product(let product): product.targets
            @unknown default: []
            }
        }.filter(\.isNative)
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
            let text = try file.text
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
                }.flatMap { index in tokens[(index + 1)...].prefix { $0.quoted || !keywords.contains($0.word) }.compactMap { $0.word.contains("$") ? nil : $0.word } }
            }
            let search = literals(after: "BASE_DIRS", exported: true).map { URL(filePath: $0, directoryHint: .isDirectory, relativeTo: base).absoluteURL }.filter(\.isDirectory)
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
        switch (metalDirectory.isDirectory, nativeDependencies.isEmpty) {
        case (true, _): true
        case (_, true): false
        case (false, false):
            try directoryURL.reading {
                try sourceFiles(withSuffix: ".swift").contains { file in try file.type == .source && String(contentsOf: file.url, encoding: .utf8).contains(interfaceConstant) }
            }
        }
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
        let first = Dictionary(indices.map { (key(self[$0]), $0) }, uniquingKeysWith: Swift.min)
        return first.values.sorted().map { self[$0] }
    }
}

extension URL {
    fileprivate var canonical: URL { resolvingSymlinksInPath().standardizedFileURL }
    fileprivate var filePath: String { path(percentEncoded: false) }
    fileprivate var exists: Bool { FileManager.default.fileExists(atPath: filePath) }
    fileprivate var isMetalSource: Bool { pathExtension == "metal" }
    fileprivate var isHeaderSource: Bool { ["", "h", "hh", "hpp", "hxx", "h++", "hp", "H", "def", "inc", "inl", "ipp", "tpp"].contains(pathExtension) }
    fileprivate var text: String { get throws(ShaderPluginError) { try reading { try String(contentsOf: self, encoding: .utf8) } } }

    fileprivate var isDirectory: Bool {
        var directory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: filePath, isDirectory: &directory) && directory.boolValue
    }

    fileprivate var isRegularFile: Bool { get throws(ShaderPluginError) { try reading { try resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true } } }

    fileprivate func reading<Value>(_ body: () throws(any Error) -> Value) throws(ShaderPluginError) -> Value {
        try Result(catching: body).mapError { error in ShaderPluginError.file(self, error) }.get()
    }

    fileprivate func regularFiles() throws(ShaderPluginError) -> [URL] {
        let entries = try reading { try FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: [.fileResourceTypeKey], options: [.skipsHiddenFiles]) }
        return try entries.map { entry throws(ShaderPluginError) -> [URL] in
            switch try entry.reading({ try entry.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType }) {
            case .regular: [entry]
            case .directory: try entry.regularFiles()
            case .symbolicLink: try entry.isRegularFile ? [entry] : []
            default: []
            }
        }.flatMap(\.self)
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(ShaderPluginError) -> [Command] {
        let localDirectories = [target.metalDirectory.canonical].filter(\.isDirectory)
        let local = try localDirectories.first.map { directory throws(ShaderPluginError) in try directory.regularFiles() } ?? []
        let module = target.sourceModule
        let declared = module?.sourceFiles.filter { $0.type != .resource } ?? []
        let generated = ((module?.pluginGeneratedSources ?? []) + (module?.pluginGeneratedResources ?? [])).filter { $0.isMetalSource || $0.isHeaderSource }
        let declaredShaders = try declared.map(\.url).filter(\.isMetalSource).filter { url throws(ShaderPluginError) in try url.isRegularFile }
        let importedMetal = try target.recursiveTargetDependencies.compactMap(\.sourceModule).filter { !$0.isNative }.filter { module throws(ShaderPluginError) in try module.holdsShaderLibrary() }
        let inherited = importedMetal.flatMap(\.nativeDependencies)
        let provided = Set(inherited.lazy.map(\.id))
        let linked = target.nativeDependencies.filter { !provided.contains($0.id) }
        let native = linked + inherited
        let modules = ([target] + native + native.flatMap(\.recursiveTargetDependencies)).uniqued(on: \.id)
        let roots = modules.filter(\.isNative)
        let owned = Set(linked.lazy.map(\.id))
        let inputs = try roots.map { root throws(ShaderPluginError) in try root.shaderInputs() }
        let nativeFiles = zip(roots, inputs).filter { owned.contains($0.0.id) }.flatMap(\.1.files)
        let kernels = Set((local + nativeFiles + declaredShaders + generated).lazy.filter(\.isMetalSource).map(\.canonical))
        return try kernels.first.map { _ throws(ShaderPluginError) -> [Command] in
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
            let inputDirectories = localDirectories + generated.map { $0.deletingLastPathComponent() }
            let publicHeaders = roots.filter { !$0.cmakeManifest.exists || !$0.directoryURL.canonical.pathComponents.starts(with: includeRoot.pathComponents) }.compactMap(\.publicHeaderDirectory)
            let headerDirectories = declaredShaders.map { $0.deletingLastPathComponent() } + publicHeaders + importedMetal.map(\.metalDirectory).filter(\.isDirectory)
            let includes = (inputDirectories + headerDirectories + search).map(\.canonical).uniqued(on: \.filePath)
            let covered = (inputDirectories + roots.map(\.directoryURL)).map(\.canonical.pathComponents)
            let remaining = includes.filter { directory in
                let path = directory.pathComponents
                return path != includeRoot.pathComponents && !covered.contains { path.starts(with: $0) } && directory.isDirectory
            }
            let included = try remaining.filter { directory in !remaining.contains { parent in parent != directory && directory.pathComponents.starts(with: parent.pathComponents) } }.map {
                directory throws(ShaderPluginError) in try directory.regularFiles()
            }.flatMap(\.self)

            let output = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
            let localPolicy = directory.appending(path: ".config/metal.cfg")
            let shared = localPolicy.exists ? localPolicy : tools.appending(path: ".config/metal.cfg")
            let configuration = [shared.canonical] + [target.metalDirectory.appending(component: "compile.cfg")].filter(\.exists).map(\.canonical)
            let includeOptions = includes.map { "-I\($0.filePath)" }
            let definitions = clangModules.flatMap(\.preprocessorDefinitions).map { "-D\($0)" }
            let packageOptions = modules.compactMap { $0 as? SystemLibraryTarget }.flatMap(\.metalSearchOptions) + definitions
            let options = (includeOptions + packageOptions).uniqued(on: \.self)
            let byPath = KeyPathComparator(\URL.filePath, comparator: String.StandardComparator.lexical)
            let textureFolder = tools.appending(path: ".config/metal-textures", directoryHint: .isDirectory)
            let map = textureFolder.appending(component: "module.modulemap")
            let textures = try [map] + textureFolder.regularFiles().filter { $0.filePath != map.filePath }.sorted(using: byPath)
            let sources = kernels.sorted(using: byPath)
            let nativeInputs = inputs.flatMap(\.files)
            let maps = Set(nativeInputs.filter { $0.lastPathComponent == "module.modulemap" }).sorted(using: byPath)
            let buildInputs = ([directory.appending(path: ".config/xcode/xcode.xcconfig")] + roots.map(\.cmakeManifest)).filter(\.exists) + maps
            let consumed = (nativeInputs + included).filter { $0.isHeaderSource || $0.isMetalSource }
            let headers = Set((local + consumed + declaredHeaders + generated).lazy.map(\.canonical)).subtracting(kernels).subtracting(configuration).sorted(using: byPath)
            let excluded = Set(
                try maps.map { file throws(ShaderPluginError) in
                    try file.text.matches(of: /(?m)^[ \t]*exclude\s+header\s+"([^"]+)"/).map { file.deletingLastPathComponent().appending(path: String($0.1)).canonical }
                }.flatMap(\.self))
            let nativeHeaders = Set(nativeInputs.lazy.filter(\.isHeaderSource).map(\.canonical)).sorted(using: byPath)
            let interface = nativeHeaders.filter { $0.pathExtension == "h" && !excluded.contains($0) }
            let script = tools.appending(path: ".config/cmake/digest.cmake")
            let constant = context.pluginWorkDirectoryURL.appending(component: "ShaderInterface.swift")
            let partitions = [configuration, sources, headers, textures].flatMap { ["--"] + $0.map(\.filePath) }
            let compiler = try Result { try context.tool(named: "MetalCompiler") }.mapError(ShaderPluginError.tool).get()
            let digest =
                ["-Dinterface_root:PATH=\(digestRoot.filePath)", "-Dinterface_include:PATH=\(includeRoot.filePath)"]
                + (interface.isEmpty ? [] : ["-Dinterface_headers:STRING=\(interface.map(\.filePath).joined(separator: ";"))"])
            let stated = ["-Dinterface_output:STRING=\(constant.filePath)", "-Dinterface_content:STRING=let \(interfaceConstant): UInt64 = 0x@digest@", "-P", script.filePath]
            let compile = [output.filePath, directory.filePath, target.name, script.filePath] + digest + ["--"] + options
            return [
                .buildCommand(
                    displayName: "Generate \(target.name) shader interface", executable: URL(filePath: "/usr/bin/env"), arguments: ["cmake"] + digest + stated,
                    inputFiles: nativeHeaders + maps + [script], outputFiles: [constant]),
                .buildCommand(
                    displayName: "Compile \(target.name) Metal library", executable: compiler.url, arguments: compile + partitions,
                    inputFiles: configuration + buildInputs + sources + headers + textures + [script, compiler.url], outputFiles: [output])
            ]
        } ?? []
    }
}
