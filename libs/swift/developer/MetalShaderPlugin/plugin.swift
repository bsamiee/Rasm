internal import Foundation
internal import PackagePlugin

// --- [COMPOSITION] ---------------------------------------------------------------------

@main struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws -> [Command] {
        let localDirectories = [target.metalDirectory].filter(\.isDirectory)
        let local = try localDirectories.flatMap { try $0.regularFiles() }
        let module = target.sourceModule
        let declared = module?.sourceFiles.filter { $0.type != .resource } ?? []
        let generatedSources = module?.pluginGeneratedSources ?? []
        let declaredShaders = try declared.map(\.url).filter(\.isMetalSource).filter { try $0.isRegularFile }
        let generatedShaders = generatedSources.filter(\.isMetalSource)
        let linked = try target.directTargets.filter(\.isNative).flatMap { try $0.directoryURL.regularFiles() }.filter(\.isMetalSource)
        let kernels = Set(local.filter(\.isMetalSource) + linked + declaredShaders + generatedShaders)
        switch kernels.first {
        case nil: return []
        case .some: break
        }

        let generatedHeaders = (generatedSources + (module?.pluginGeneratedResources ?? [])).filter(\.isHeaderSource)
        let declaredHeaders = try declared.filter { $0.type == .header || $0.url.isHeaderSource }.map(\.url).filter { try $0.isRegularFile }
        let importedMetal = target.recursiveTargetDependencies.compactMap { $0 as? SwiftSourceModuleTarget }.filter(\.metalDirectory.isDirectory)
        let native = (target.directTargets + importedMetal.flatMap(\.directTargets)).filter(\.isNative)
        let modules = ([target] + native + native.flatMap(\.recursiveTargetDependencies)).uniqued(on: \.id)
        let search = modules.compactMap { $0 as? ClangSourceModuleTarget }.flatMap { module in
            let base = URL(filePath: module.directoryURL.filePath, directoryHint: .isDirectory)
            return module.headerSearchPaths.map { path in URL(filePath: path, directoryHint: .isDirectory, relativeTo: base).absoluteURL.standardizedFileURL }
        }
        let inputDirectories = localDirectories + (generatedShaders + generatedHeaders).map { $0.deletingLastPathComponent() }
        let headerDirectories = declaredShaders.map { $0.deletingLastPathComponent() } + modules.compactMap(\.publicHeaderDirectory) + importedMetal.map(\.metalDirectory)
        let includes = (inputDirectories + headerDirectories + search).uniqued(on: \.filePath)
        let localRoots = Set(inputDirectories.map(\.filePath))
        let headerRoots = Set(headerDirectories.map(\.filePath))
        let included = try includes.filter { $0.isDirectory && !localRoots.contains($0.filePath) }.flatMap { directory in
            try directory.regularFiles(recursive: headerRoots.contains(directory.filePath) || !headerDirectories.contains { $0.pathComponents.starts(with: directory.pathComponents) })
        }

        let output = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
        let directory = context.package.directoryURL
        let configuration = [directory.appending(path: ".config/metal.cfg")].filter(\.exists)
        let includeOptions = includes.map { "-I\($0.filePath)" }
        let packageOptions = modules.compactMap { $0 as? SystemLibraryTarget }.flatMap(\.compilerFlags).filter { $0.count > 2 && ($0.hasPrefix("-I") || $0.hasPrefix("-F")) }
        let options = configuration.flatMap { ["--config", $0.filePath] } + (includeOptions + packageOptions).uniqued(on: \.self)
        let sources = kernels.sorted { lhs, rhs in lhs.filePath < rhs.filePath }
        let headers = Set(local + included + declaredHeaders + generatedHeaders).subtracting(kernels).subtracting(configuration).sorted { lhs, rhs in lhs.filePath < rhs.filePath }
        let partitions = [configuration, sources, headers].flatMap { ["--"] + $0.map(\.filePath) }
        return [
            .buildCommand(
                displayName: "Compile \(target.name) Metal library", executable: try context.tool(named: "MetalCompiler").url,
                arguments: [output.filePath, directory.filePath] + options + partitions, inputFiles: configuration + sources + headers, outputFiles: [output])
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
    fileprivate var isHeaderSource: Bool { ["", "h", "hh", "hpp", "hxx", "h++", "hp", "H", "def", "metalh", "inc", "inl", "ipp", "tpp"].contains(pathExtension) }

    fileprivate var isDirectory: Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: filePath, isDirectory: &directory) && directory.boolValue
    }

    fileprivate var isRegularFile: Bool { get throws { try resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true } }

    fileprivate func regularFiles(recursive: Bool = true) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        switch try resolvingSymlinksInPath().resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType {
        case .regular: return [self]
        case .directory: break
        default: return []
        }
        var failure: (any Error)?
        let options: FileManager.DirectoryEnumerationOptions = recursive ? [.skipsHiddenFiles] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        let entries = FileManager.default.enumerator(
            at: self, includingPropertiesForKeys: Array(keys), options: options,
            errorHandler: { _, error in
                failure = error
                return false
            })
        let files = try entries?.compactMap { $0 as? URL }.filter { file in
            let kind = try file.resourceValues(forKeys: keys)
            return try kind.isRegularFile == true || (kind.isSymbolicLink == true && file.isRegularFile)
        }
        return switch (failure, files) {
        case (let error?, _): throw error
        case (nil, let urls?): urls
        case (nil, nil): throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: self])
        }
    }
}
