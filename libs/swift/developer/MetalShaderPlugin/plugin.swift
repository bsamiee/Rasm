internal import Foundation
internal import PackagePlugin

// --- [COMPOSITION] ---------------------------------------------------------------------

@main struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws -> [Command] {
        let root = target.metalDirectory
        let listing = [root.appending(component: "Inputs.xcfilelist")].filter(\.exists)
        let listed = try listing.flatMap { file in
            try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline).map { path in URL(filePath: String(path), relativeTo: root).absoluteURL.standardizedFileURL }
        }
        let localDirectories = [root].filter(\.isDirectory)
        let listedDirectories = listed.filter(\.isDirectory)
        let local = try (localDirectories + listed).flatMap { try $0.regularFiles() }
        let module = target.sourceModule
        let declared = module?.sourceFiles.filter { $0.type != .resource } ?? []
        let generatedSources = module?.pluginGeneratedSources ?? []
        let declaredShaders = try declared.map(\.url).filter(\.isMetalSource).filter { try $0.isRegularFile }
        let generatedShaders = generatedSources.filter(\.isMetalSource)
        let kernels = Set(local.filter(\.isMetalSource) + declaredShaders + generatedShaders)
        switch kernels.first {
        case nil: return []
        case .some: break
        }

        let generatedHeaders = (generatedSources + (module?.pluginGeneratedResources ?? [])).filter(\.isHeaderSource)
        let declaredHeaders = try declared.filter { $0.type == .header || $0.url.isHeaderSource }.map(\.url).filter { try $0.isRegularFile }
        let dependencies = target.recursiveTargetDependencies
        let importedMetal = dependencies.compactMap { $0 as? SwiftSourceModuleTarget }.filter(\.metalDirectory.isDirectory)
        let native = (target.directTargets + importedMetal.flatMap(\.directTargets)).filter { $0 is ClangSourceModuleTarget || $0 is SystemLibraryTarget }
        var visited = Set([target.id])
        let modules = [target] + (native + native.flatMap(\.recursiveTargetDependencies)).filter { visited.insert($0.id).inserted }
        let moduleRoots = modules.compactMap(\.publicHeaderDirectory)
        let search = modules.compactMap { $0 as? ClangSourceModuleTarget }.flatMap { module in
            let base = URL(filePath: module.directoryURL.filePath, directoryHint: .isDirectory)
            return module.headerSearchPaths.map { path in URL(filePath: path, directoryHint: .isDirectory, relativeTo: base).absoluteURL.standardizedFileURL }
        }
        let shaderDirectories = declaredShaders.map { $0.deletingLastPathComponent() }
        let generatedDirectories = (generatedShaders + generatedHeaders).map { $0.deletingLastPathComponent() }
        let headerDirectories = shaderDirectories + moduleRoots + importedMetal.map(\.metalDirectory)
        var seen = Set<String>()
        let inputDirectories = localDirectories + listedDirectories + generatedDirectories
        let includes = (inputDirectories + headerDirectories + search).filter { seen.insert($0.filePath).inserted }
        let localRoots = Set(inputDirectories.map(\.filePath))
        let headerRoots = Set(headerDirectories.map(\.filePath))
        let included = try includes.filter { $0.isDirectory && !localRoots.contains($0.filePath) }.flatMap { directory in
            let sharedPrefix = !headerRoots.contains(directory.filePath) && headerDirectories.contains { $0.pathComponents.starts(with: directory.pathComponents) }
            return try directory.regularFiles(recursive: !sharedPrefix)
        }

        let output = context.pluginWorkDirectoryURL.appending(component: "default.metallib")
        let directory = context.package.directoryURL
        let configuration = directory.appending(path: ".config/xcode", directoryHint: .isDirectory)
        let settings = [configuration.appending(component: "xcode.xcconfig")].filter(\.exists)
        let configs = [configuration.appending(component: "metal.cfg"), root.appending(component: "metal.rsp")].filter(\.exists)
        let deployment = try settings.compactMap { file in
            try String(contentsOf: file, encoding: .utf8).firstMatch(of: /(?m)^MACOSX_DEPLOYMENT_TARGET\s*=\s*(\S+)/).map { "-mmacosx-version-min=\($0.1)" }
        }
        let options = configs.flatMap { file in file.pathExtension == "rsp" ? ["@\(file.filePath)"] : ["--config", file.filePath] }
        let includeOptions = includes.map { "-I\($0.filePath)" }
        var seenOptions = Set(includeOptions)
        let packageOptions = modules.compactMap { $0 as? SystemLibraryTarget }.flatMap(\.compilerFlags).filter { option in
            option.count > 2 && (option.hasPrefix("-I") || option.hasPrefix("-F")) && seenOptions.insert(option).inserted
        }
        let compilerOptions = ["-gline-tables-only"] + deployment + options + includeOptions + packageOptions
        let configured = try Self.configuredSearchPaths(options: compilerOptions, in: directory)
        let known = Set(includes.map(\.standardizedFileURL.pathComponents))
        let additional = try Set(configured).filter { !known.contains($0.pathComponents) && $0.exists }.flatMap { try $0.regularFiles() }
        let metadata = settings + configs
        let sources = kernels.sorted { lhs, rhs in lhs.filePath < rhs.filePath }
        let headers = Set(local + included + declaredHeaders + generatedHeaders + additional).subtracting(kernels).subtracting(metadata + listing).sorted { lhs, rhs in lhs.filePath < rhs.filePath }
        let arguments = [output.filePath, directory.filePath] + compilerOptions
        let partitions = [metadata, sources, headers].flatMap { ["--"] + $0.map(\.filePath) }
        return [
            .buildCommand(
                displayName: "Compile \(target.name) Metal library", executable: try context.tool(named: "MetalCompiler").url, arguments: arguments + partitions,
                inputFiles: metadata + listing + sources + headers, outputFiles: [output])
        ]
    }

    private static func configuredSearchPaths(options: [String], in directory: URL) throws -> [URL] {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.currentDirectoryURL = directory
        process.arguments =
            ["--sdk", "macosx", "metal"] + options + [
                "-M", "-MG", "-v", "-nostdinc", "-fno-modules", "-Xclang", "-fno-include-default-header", "-resource-dir", "/dev/null", "-x", "metal", "/dev/null"
            ]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let report = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        switch (process.terminationStatus, report.firstMatch(of: /(?ms)^#include "\.\.\." search starts here:\n(.*?)^End of search list\.$/)) {
        case (0, let list?):
            return list.1.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(" ") }.map { line in
                let path = line.dropFirst().replacing(#/ \((?:framework directory|headermap)\)$/#, with: "")
                return URL(filePath: String(path), relativeTo: directory).absoluteURL.standardizedFileURL
            }
        default: throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: report])
        }
    }
}

// --- [PROPERTIES] ----------------------------------------------------------------------

extension Target {
    fileprivate var metalDirectory: URL { directoryURL.appending(component: "Metal", directoryHint: .isDirectory) }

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
