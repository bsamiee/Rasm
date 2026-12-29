internal import AsyncAlgorithms
internal import Concurrency
internal import CryptoKit
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

private enum CompilerError: LocalizedError {
    case underlying(any Error)
    case modifiedInputs([String])
    case failed(TerminationStatus)

    var errorDescription: String? {
        switch self {
        case .underlying(let error as Errno): error.description
        case .underlying(let error): error.localizedDescription
        case .modifiedInputs(let paths): "Metal inputs changed during compilation: \(paths.joined(separator: ", "))"
        case .failed(let status): "Metal compiler exited with \(status)"
        }
    }

    static func catching<Value>(_ body: () throws(any Error) -> Value) throws(Self) -> Value { try Result(catching: body).mapError(Self.underlying).get() }
}

private struct Tool: Sendable {
    let executable: Executable
    let environment: Environment
    let directory: FilePath

    func run(_ arguments: [String]) async throws(CompilerError) -> String {
        let result = try await Result { () async throws(any Error) in
            try await Subprocess.run(executable, arguments: Arguments(arguments), environment: environment, workingDirectory: directory, output: .string(limit: .max), error: .data(limit: .max))
        }.mapError(CompilerError.underlying).get()
        try CompilerError.catching { try FileHandle.standardError.write(contentsOf: result.standardError) }
        return switch result.terminationStatus.isSuccess {
        case true: result.standardOutput
        case false: throw .failed(result.terminationStatus)
        }
    }
}

private struct Library: Codable, Equatable, Sendable {
    struct Object: Codable, Equatable, Sendable {
        let id: UUID
        let headers: Set<String>

        func file(in directory: URL) -> URL { directory.appending(component: id.uuidString).appendingPathExtension("air") }
    }

    var inputs: [String: Data]
    let headers: Set<String>
    var objects: [String: Object]
    var linkInputs: [UUID] = []
    var output: Data?

    func save(to file: URL) throws(CompilerError) { try CompilerError.catching { try PropertyListEncoder().encode(self).write(to: file, options: .atomic) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func fingerprint(_ parts: [Data]) -> Data { Data(SHA256.hash(data: Data(parts.flatMap { part in SHA256.hash(data: part) }))) }

extension URL {
    fileprivate var resolvedURL: URL { resolvingSymlinksInPath().standardizedFileURL }
    fileprivate var directoryPrefix: String { filePath.string.hasSuffix("/") ? filePath.string : filePath.string + "/" }
    fileprivate var exists: Bool { FileManager.default.fileExists(atPath: filePath.string) }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalCompiler: Sendable {
    let output: URL
    let directory: URL
    let options: [String]
    let configuration: [String]
    let sources: [String]
    let layout: String
    let headers: [String]
    let module: [String]

    private var rootPath: String { directory.filePath.string }

    static func main() async {
        let parts = CommandLine.arguments.dropFirst().split(separator: "--", maxSplits: 4, omittingEmptySubsequences: false)
        do {
            switch (parts.count, parts.first?.first, parts.first?.dropFirst().first, parts.dropFirst(2).first?.last) {
            case (5, let output?, let directory?, let layout?) where !parts[4].isEmpty && Set(parts[2]).count == parts[2].count:
                let compiler = Self(
                    output: URL(filePath: output), directory: URL(filePath: directory, directoryHint: .isDirectory).resolvedURL, options: Array(parts[0].dropFirst(2)), configuration: Array(parts[1]),
                    sources: Array(parts[2].dropLast()), layout: layout, headers: Array(parts[3]), module: Array(parts[4]))
                try await compiler.build()
            default: exit(EX_USAGE)
            }
        } catch {
            _ = Result { try FileHandle.standardError.write(contentsOf: Data("error: \(error.localizedDescription)\n".utf8)) }
            exit(EXIT_FAILURE)
        }
    }

    private func build() async throws(CompilerError) {
        let manager = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        let developerDirectory = environment["DEVELOPER_DIR"].flatMap { directory in URL(filePath: directory).pathExtension == "xctoolchain" ? nil : directory }
        let toolEnvironment = Environment.inherit.updating(["SDKROOT": nil, "TOOLCHAINS": nil, "DEVELOPER_DIR": developerDirectory])
        let xcrun = Tool(executable: .name("xcrun"), environment: toolEnvironment, directory: directory.filePath)
        let queries = [["--find", "metal"], ["--show-sdk-path"], ["--show-sdk-build-version"], ["metal", "--version"], ["metal", "-print-resource-dir"]]
        let toolchain = try await queries.concurrentMap { query async throws(CompilerError) in try await xcrun.run(["--sdk", "macosx"] + query).trimmingCharacters(in: .whitespacesAndNewlines) }
        let sdk = toolchain[1]
        let metal = Tool(executable: .path(FilePath(toolchain[0])), environment: toolEnvironment.updating(["SDKROOT": sdk]), directory: xcrun.directory)
        let search = ["CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "MACOSX_DEPLOYMENT_TARGET"].compactMap { key in environment[key].map { "\(key)=\($0)" } }
        let debugInformation = environment["MTL_ENABLE_DEBUG_INFO"] ?? (environment["CONFIGURATION"] == "Debug" ? "INCLUDE_SOURCE" : nil)
        let recordSources = debugInformation == "INCLUDE_SOURCE" ? ["-frecord-sources"] : []
        let debug = debugInformation == "YES" || !recordSources.isEmpty ? ["-gline-tables-only"] + recordSources : []
        let prefixMap = debug.isEmpty ? [] : ["-fdebug-prefix-map=\(directory.directoryPrefix)=/^checkout/"]
        let math = [
            (setting: "MTL_MATH_MODE", flag: "-fmetal-math-mode", values: ["RELAXED", "SAFE", "FAST"]),
            (setting: "MTL_MATH_FP32_FUNCTIONS", flag: "-fmetal-math-fp32-functions", values: ["PRECISE", "FAST"])
        ].compactMap { option in environment[option.setting].flatMap { option.values.contains($0) ? "\(option.flag)=\($0.lowercased())" : nil } }
        let optimization = environment["MTL_OPTIMIZATION_LEVEL"] == "s" ? ["-Os"] : []
        let configurations = configuration.map(portablePath)
        let common = configurations.prefix(1).flatMap { ["--config", $0] } + portableOptions(options)
        let base = common + configurations.dropFirst().map { "@" + $0 } + math + optimization
        let compile = base + debug
        let link = common + recordSources
        let settings = configurations + module.map(portablePath)
        let shaderKeys = sources.map(portablePath)
        let identity = toolchain + search
        let library = environment["TARGET_NAME"].map { [$0] } ?? shaderKeys
        let key = fingerprint([identity, compile, link, settings, library].map { Data($0.joined(separator: "\0").utf8) }).hexEncodedString()
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = unsafe confstr(_CS_DARWIN_USER_CACHE_DIR, &path, Int(PATH_MAX))
        let userCache = count > 0 && count <= path.count ? String(validating: path.prefix(count - 1), as: UTF8.self) : nil
        let roots = [environment["METAL_AIR_CACHE_DIR"], userCache, environment["CCHROOT"], environment["XDG_CACHE_HOME"]]
        let baseDirectory = roots.compactMap(\.self).first { !$0.isEmpty }.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? URL.cachesDirectory
        let store = baseDirectory.appending(component: "metal-air", directoryHint: .isDirectory).resolvedURL
        let cache = store.appending(path: "libraries/\(key)", directoryHint: .isDirectory)
        try CompilerError.catching { try manager.createDirectory(at: cache, withIntermediateDirectories: true) }
        let lock = try await lock(cache.appending(component: "Library.lock"))
        defer { _ = try? lock.close() }

        let manifest = cache.appending(component: "Library.plist")
        let previous = try? PropertyListDecoder().decode(Library.self, from: Data(contentsOf: manifest))
        let generated = URL(filePath: layout)
        let layoutFile = cache.appending(component: generated.lastPathComponent)
        switch try existingDigest(layoutFile) == digest(generated) {
        case true: ()
        case false: try CompilerError.catching { try Data(contentsOf: generated).write(to: layoutFile, options: .atomic) }
        }
        let stamp = layoutFile.filePath.string
        let sourceKeys = shaderKeys + [stamp]
        let declared = Set(settings + sourceKeys)
        let headerKeys = Set(headers.lazy.map(portablePath))
        let inventory = headerKeys.union(shaderKeys)
        let tracked = Set(sourceKeys.lazy.flatMap { previous?.objects[$0]?.headers ?? [] })
        let present = try tracked.subtracting(declared).map { path throws(CompilerError) in (path, try existingDigest(URL(filePath: resolvedPath(path)))) }
        let inputs = try fingerprints(declared).merging(Dictionary(uniqueKeysWithValues: present).compactMapValues(\.self)) { first, _ in first }
        let recorded = previous?.inputs ?? [:]
        let changed = Set(inputs.keys).union(recorded.keys).filter { inputs[$0] != recorded[$0] }
        let reusable = changed.isDisjoint(with: settings) ? previous?.objects ?? [:] : [:]
        let candidates = sourceKeys.filter { source in
            reusable[source].map { object in !changed.contains(source) && changed.isDisjoint(with: object.headers) && object.file(in: cache).exists } ?? false
        }
        let excluded =
            [sdk, toolchain[4]].map { URL(filePath: $0, directoryHint: .isDirectory).resolvedURL.directoryPrefix } + [store.appending(component: "pcm", directoryHint: .isDirectory).directoryPrefix]
        let dependencyOptions = ["-MP", "-MT", "shader"]
        let shaders = candidates.filter { $0 != stamp }
        let (stale, scannedModule): ([String], [String]?)
        switch (inventory.isSubset(of: previous?.headers ?? []), shaders.isEmpty) {
        case (false, false):
            let moduleFlags = try await textureModule(in: store, metal: metal, identity: identity, options: base, inputs: inputs)
            let report = try await metal.run(compile + prefixMap + moduleFlags + ["-M", "-MG"] + dependencyOptions + shaders)
            let entries = report.split(separator: /(?m)^shader:/).map { dependencies($0, excluding: excluded) }
            let outdated = shaders.enumerated().lazy.filter { index, source in entries.count != shaders.count || reusable[source]?.headers != entries[index] }
            (stale, scannedModule) = (outdated.map(\.element), moduleFlags)
        default: (stale, scannedModule) = ([], nil)
        }

        let unchanged = Set(candidates).subtracting(stale)
        let missing = sourceKeys.filter { !unchanged.contains($0) }
        let snapshot = try missing.isEmpty ? inputs : inputs.merging(fingerprints(headerKeys.subtracting(inputs.keys))) { first, _ in first }
        var state = Library(inputs: snapshot, headers: inventory, objects: reusable.filter { unchanged.contains($0.key) })
        let moduleFlags: [String] =
            switch scannedModule {
            case _ where missing.allSatisfy({ $0 == stamp }): []
            case let flags?: flags
            case nil: try await textureModule(in: store, metal: metal, identity: identity, options: base, inputs: snapshot)
            }
        let arguments = compile + prefixMap
        try await missing.async.forEach { source async throws(CompilerError) in
            let id = UUID()
            let file = cache.appending(component: id.uuidString).appendingPathExtension("air")
            let flags = source == stamp ? arguments : arguments + moduleFlags
            let report = try await metal.run(flags + ["-c", source, "-o", file.filePath.string, "-MD", "-MF", "-"] + dependencyOptions)
            let headers = dependencies(report[...], excluding: excluded)
            let files = try fingerprints(headers.union([source]).union(settings), matching: snapshot)
            state.objects[source] = Library.Object(id: id, headers: headers)
            state.inputs.merge(files) { first, _ in first }
            try state.save(to: manifest)
        }

        let compiled = sourceKeys.compactMap { state.objects[$0] }
        let dependenciesToHash = Set(compiled.lazy.flatMap(\.headers)).union(declared)
        state.inputs = try missing.isEmpty ? inputs.filter { dependenciesToHash.contains($0.key) } : fingerprints(dependenciesToHash, matching: state.inputs)
        state.linkInputs = compiled.map(\.id)
        let artifact = cache.appending(component: output.lastPathComponent)
        let existing = try existingDigest(artifact)
        switch previous {
        case let prior? where prior.linkInputs == state.linkInputs && existing != nil && prior.output == existing: state.output = prior.output
        default:
            let target = cache.appending(component: UUID().uuidString).appendingPathExtension(output.pathExtension)
            defer { _ = try? manager.removeItem(at: target) }
            _ = try await metal.run(link + compiled.map { $0.file(in: cache).filePath.string } + ["-o", target.filePath.string])
            state.output = try digest(target)
            try CompilerError.catching { try target.filePath.rename(to: artifact.filePath) }
        }
        switch state == previous {
        case true: ()
        case false:
            try state.save(to: manifest)
            let used = Set(compiled.lazy.map { $0.file(in: cache).lastPathComponent })
            try CompilerError.catching {
                try manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).filter { $0.pathExtension == "air" && !used.contains($0.lastPathComponent) }.forEach(
                    manager.removeItem(at:))
            }
        }
        switch try existingDigest(output) == state.output {
        case true: ()
        case false: try CompilerError.catching { try Data(contentsOf: artifact, options: .mappedIfSafe).write(to: output, options: .atomic) }
        }
    }

    private func textureModule(in store: URL, metal: Tool, identity: [String], options: [String], inputs: [String: Data]) async throws(CompilerError) -> [String] {
        let search = ["-I", "-isystem", "-F"]
        let ignored = search + ["-mllvm"]
        let flags = options.enumerated().compactMap { index, argument in
            let path = index > 0 && ignored.contains(options[index - 1])
            return path || ignored.contains(where: argument.hasPrefix) ? nil : argument
        }
        let sources = module.map { URL(filePath: $0) }
        let dependencies = (configuration + module).map(portablePath)
        let name = "textures"
        let moduleCache = "Modules"
        func modules(in directory: String) -> [String] { ["-fmodules-validate-input-files-content", "-fmodules-cache-path=\(directory)"] }
        let emit = ["-Xclang", "-emit-module", "-Xclang", "-fmodule-name=\(name)", "-x", "metal", "-c"]
        let recipe = flags + modules(in: moduleCache) + emit + sources.map(\.lastPathComponent)
        let key = fingerprint((identity + recipe).map { Data($0.utf8) } + dependencies.compactMap { inputs[$0] }).hexEncodedString()
        let folder = store.appending(path: "pcm/\(key)", directoryHint: .isDirectory)
        let pcm = folder.appending(component: name).appendingPathExtension("pcm")
        let moduleFlags = modules(in: folder.appending(component: moduleCache, directoryHint: .isDirectory).filePath.string)
        let manager = FileManager.default
        try CompilerError.catching { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        let lock = try await lock(folder.appending(component: "module.lock"))
        defer { _ = try? lock.close() }
        let copies = sources.map { folder.appending(component: $0.lastPathComponent) }
        switch pcm.exists && copies.allSatisfy(\.exists) {
        case true: ()
        case false:
            let staged = folder.appending(component: UUID().uuidString).appendingPathExtension("pcm")
            defer { _ = try? manager.removeItem(at: staged) }
            try CompilerError.catching { try zip(sources, copies).forEach { source, copy in try Data(contentsOf: source).write(to: copy, options: .atomic) } }
            _ = try await metal.run(flags + moduleFlags + emit + [copies[0].filePath.string, "-o", staged.filePath.string])
            let captured = try fingerprints(Set(dependencies))
            switch dependencies.filter({ captured[$0] != inputs[$0] }) {
            case []: try CompilerError.catching { try staged.filePath.rename(to: pcm.filePath) }
            case let changed: throw .modifiedInputs(changed)
            }
        }
        return moduleFlags + ["-Xclang", "-fmodule-file=\(pcm.filePath.string)"]
    }

    private func dependencies(_ report: Substring, excluding prefixes: [String]) -> Set<String> {
        let escapedPath = /(\\*)\\([ \t])|\\([#:])|\$\$/
        let rules = report.split(separator: "\n\n").dropFirst()
        let dependencies = rules.compactMap { rule -> String? in
            let target = rule.trimmingCharacters(in: .newlines).dropLast()
            let path = target.replacing(escapedPath) { match -> String in
                let preceding = (match.output.1?.count ?? 0) / 2
                let literal: Substring = match.output.2 ?? match.output.3 ?? "$"
                return String(repeating: "\\", count: preceding) + String(literal)
            }
            let absolute = URL(filePath: String(path), relativeTo: directory).absoluteURL.resolvedURL.filePath.string
            return prefixes.contains(where: absolute.hasPrefix) ? nil : portablePath(absolute)
        }
        return Set(dependencies)
    }

    private func portablePath(_ path: String) -> String {
        let standardized = resolvedPath(path)
        let prefix = directory.directoryPrefix
        return standardized == rootPath ? "." : standardized.hasPrefix(prefix) ? String(standardized.dropFirst(prefix.count)) : standardized
    }

    private func resolvedPath(_ path: String) -> String { URL(filePath: path, relativeTo: directory).absoluteURL.standardizedFileURL.filePath.string }

    private func portableOptions(_ arguments: [String]) -> [String] {
        let pathFlags = Set(["-I", "-isystem", "-F"])
        return arguments.enumerated().map { index, argument in
            let followsPathFlag = index > 0 && pathFlags.contains(arguments[index - 1])
            return switch (followsPathFlag, argument) {
            case (true, _): portablePath(argument)
            case (false, let flag) where flag.hasPrefix("-isystem") && flag.count > 8: "-isystem" + portablePath(String(flag.dropFirst(8)))
            case (false, let flag) where flag.hasPrefix("-I") && flag.count > 2: "-I" + portablePath(String(flag.dropFirst(2)))
            case (false, let flag) where flag.hasPrefix("-F") && flag.count > 2: "-F" + portablePath(String(flag.dropFirst(2)))
            default: argument
            }
        }
    }

    private func fingerprints(_ paths: Set<String>, matching previous: [String: Data] = [:]) throws(CompilerError) -> [String: Data] {
        let captured = try Dictionary(uniqueKeysWithValues: paths.map { path throws(CompilerError) in (path, try digest(URL(filePath: resolvedPath(path)))) })
        let modified = paths.filter { path in previous[path].map { $0 != captured[path] } ?? false }
        return switch modified.sorted() {
        case []: captured
        case let paths: throw .modifiedInputs(paths)
        }
    }

    private func existingDigest(_ url: URL) throws(CompilerError) -> Data? {
        do throws(CompilerError) { return try digest(url) } catch .underlying(let error as CocoaError) where error.code == .fileReadNoSuchFile { return nil }
    }

    private func digest(_ url: URL) throws(CompilerError) -> Data { try CompilerError.catching { Data(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))) } }

    private func lock(_ file: URL) async throws(CompilerError) -> FileDescriptor {
        let descriptor = try CompilerError.catching { try FileDescriptor.open(file.filePath, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite) }
        do throws(Errno) {
            try await descriptor.lock(.exclusive)
            return descriptor
        } catch {
            _ = try? descriptor.close()
            throw .underlying(error)
        }
    }
}
