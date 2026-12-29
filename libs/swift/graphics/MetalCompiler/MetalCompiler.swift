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
    case failed(Executable, TerminationStatus)

    var errorDescription: String? {
        switch self {
        case .underlying(let error as Errno): error.description
        case .underlying(let error): error.localizedDescription
        case .modifiedInputs(let paths): "Metal inputs changed during compilation: \(paths.joined(separator: ", "))"
        case .failed(let tool, let status): "\(tool) exited with \(status)"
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
            try await Subprocess.run(executable, arguments: Arguments(arguments), environment: environment, workingDirectory: directory, output: .string(limit: .max), error: .currentStandardError)
        }.mapError(CompilerError.underlying).get()
        return switch result.terminationStatus.isSuccess {
        case true: result.standardOutput
        case false: throw .failed(executable, result.terminationStatus)
        }
    }
}

private struct Library: Codable, Equatable, Sendable {
    struct Object: Codable, Equatable, Sendable {
        let file: String
        let headers: Set<String>
    }

    var inputs: [String: Data]
    let headers: Set<String>
    var objects: [String: Object]
    var linkInputs: [String] = []
    var output: Data?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func fingerprint(_ parts: [Data]) -> Data { Data(SHA256.hash(data: Data(parts.flatMap { part in SHA256.hash(data: part) }))) }

extension URL {
    fileprivate var resolvedURL: URL { resolvingSymlinksInPath().standardizedFileURL }
    fileprivate var directoryPrefix: String { filePath.string == "/" ? "/" : filePath.string + "/" }
    fileprivate var exists: Bool { FileManager.default.fileExists(atPath: filePath.string) }

    fileprivate func cached<Value: Decodable>() throws(CompilerError) -> Value? { try CompilerError.catching { try contents().flatMap { try? PropertyListDecoder().decode(Value.self, from: $0) } } }

    fileprivate func save(_ value: some Encodable) throws(CompilerError) { try CompilerError.catching { try PropertyListEncoder().encode(value).write(to: self, options: .atomic) } }

    fileprivate func lock(_ name: String) async throws(CompilerError) -> FileDescriptor {
        do {
            try createDirectory()
            let owner = OwnedFileDescriptor(try FileDescriptor.open(appending(component: name).filePath, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite))
            try await owner.descriptor.lock(.exclusive)
            return owner.relinquish()
        } catch { throw .underlying(error) }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalCompiler: Sendable {
    let directory: URL

    static func main() async {
        let parts = CommandLine.arguments.dropFirst().split(separator: "--", omittingEmptySubsequences: false).map { Array($0) }
        do {
            switch parts.count {
            case 6 where parts[0].count >= 4 && !parts[2].isEmpty && !parts[3].isEmpty && !parts[5].isEmpty:
                let command = parts[0]
                let compiler = Self(directory: URL(filePath: command[1], directoryHint: .isDirectory).resolvedURL)
                try await compiler.build(
                    output: URL(filePath: command[0]), target: command[2], script: command[3], interface: Array(command.dropFirst(4)), options: parts[1],
                    configuration: parts[2].map(compiler.portablePath), sources: parts[3].map(compiler.portablePath), headers: Set(parts[4].lazy.map(compiler.portablePath)),
                    module: parts[5].map(compiler.portablePath))
            default: exit(EX_USAGE)
            }
        } catch {
            _ = Result { try FileHandle.standardError.write(contentsOf: Data("error: \(error.localizedDescription)\n".utf8)) }
            exit(EXIT_FAILURE)
        }
    }

    private func build(
        output: URL, target: String, script: String, interface: [String], options: [String], configuration: [String], sources: [String], headers: Set<String>, module: [String]
    ) async throws(CompilerError) {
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
        let (debug, recordSources): (Bool, [String]) =
            switch environment["MTL_ENABLE_DEBUG_INFO"] ?? (environment["CONFIGURATION"] == "Debug" ? "INCLUDE_SOURCE" : nil) {
            case "INCLUDE_SOURCE": (true, ["-frecord-sources"])
            case "YES": (true, [])
            default: (false, [])
            }
        func debugOptions(_ root: String) -> [String] { debug ? ["-gline-tables-only", "-fdebug-prefix-map=\(root)=/^checkout/"] + recordSources : [] }
        let math = [
            (setting: "MTL_MATH_MODE", flag: "-fmetal-math-mode", values: ["RELAXED", "SAFE", "FAST"]),
            (setting: "MTL_MATH_FP32_FUNCTIONS", flag: "-fmetal-math-fp32-functions", values: ["PRECISE", "FAST"])
        ].compactMap { option in environment[option.setting].flatMap { option.values.contains($0) ? "\(option.flag)=\($0.lowercased())" : nil } }
        let optimization = environment["MTL_OPTIMIZATION_LEVEL"] == "s" ? ["-Os"] : []
        let policy = ["--config", configuration[0]]
        let overrides = configuration.dropFirst().map { "@" + $0 } + math + optimization
        let common = policy + options.map { option in ["-isystem", "-I", "-F"].first(where: option.hasPrefix).map { $0 + portablePath(String(option.dropFirst($0.count))) } ?? option }
        let compile = common + overrides
        let link = common + recordSources
        let settings = configuration + module
        let identity = toolchain + search
        let key = fingerprint([identity, compile + debugOptions("./"), link, settings, [target]].map { Data($0.joined(separator: "\0").utf8) }).hexEncodedString()
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = unsafe confstr(_CS_DARWIN_USER_CACHE_DIR, &path, Int(PATH_MAX))
        let userCache = count > 0 && count <= path.count ? String(validating: path.prefix(count - 1), as: UTF8.self) : nil
        let roots = [environment["METAL_AIR_CACHE_DIR"], userCache, environment["CCHROOT"], environment["XDG_CACHE_HOME"]]
        let baseDirectory = roots.compactMap(\.self).first { !$0.isEmpty }.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? URL.cachesDirectory
        let store = baseDirectory.appending(component: "metal-air", directoryHint: .isDirectory).resolvedURL
        let cache = store.appending(path: "libraries/\(key)", directoryHint: .isDirectory)
        let lock = try await cache.lock("Library.lock")
        defer { _ = try? lock.close() }

        let manifest = cache.appending(component: "Library.plist")
        let previous: Library? = try manifest.cached()
        let stamp = cache.appending(component: "layout.metal").filePath.string
        let cmake = Tool(executable: .name("cmake"), environment: .inherit, directory: xcrun.directory)
        _ = try await cmake.run(interface + ["-Dinterface_output:STRING=\(stamp)", "-Dinterface_content:STRING=[[visible]] void layout_@digest@() {}", "-P", script])
        let sourceKeys = sources + [stamp]
        let declared = Set(settings + sourceKeys)
        let inventory = headers.union(sources)
        let tracked = Set(sourceKeys.lazy.flatMap { previous?.objects[$0]?.headers ?? [] })
        let inputs = try fingerprints(declared, tracking: tracked)
        let recorded = previous?.inputs ?? [:]
        let changed = Set(inputs.keys).union(recorded.keys).filter { inputs[$0] != recorded[$0] }
        let reusable = changed.isDisjoint(with: settings) ? previous?.objects ?? [:] : [:]
        let candidates = Set(
            sourceKeys.filter { source in
                reusable[source].map { object in !changed.contains(source) && changed.isDisjoint(with: object.headers) && cache.appending(component: object.file).exists } ?? false
            })
        let excluded =
            [sdk, toolchain[4]].map { URL(filePath: $0, directoryHint: .isDirectory).resolvedURL.directoryPrefix } + [store.appending(component: "pcm", directoryHint: .isDirectory).directoryPrefix]
        let dependencyOptions = ["-MP", "-MT", "shader"]
        let scan = inventory.isSubset(of: previous?.headers ?? []) ? [] : sources.filter(candidates.contains)
        let moduleOptions = policy + options.filter { $0.hasPrefix("-D") } + overrides
        let moduleFlags =
            try await scan.isEmpty && sources.allSatisfy(candidates.contains)
            ? [] : textureModule(in: store, metal: metal, identity: identity, flags: moduleOptions, module: module, settings: settings, inputs: inputs)
        let arguments = compile + debugOptions(directory.directoryPrefix)
        let stale: [String]
        switch scan {
        case []: stale = []
        default:
            let report = try await metal.run(arguments + moduleFlags + ["-M", "-MG"] + dependencyOptions + scan)
            let entries = report.split(separator: /(?m)^shader:/).map { dependencies($0, excluding: excluded) }
            stale = scan.indices.compactMap { index in entries.count == scan.count && reusable[scan[index]]?.headers == entries[index] ? nil : scan[index] }
        }

        let unchanged = candidates.subtracting(stale)
        let missing = sourceKeys.filter { !unchanged.contains($0) }
        let snapshot = try missing.isEmpty ? inputs : inputs.merging(fingerprints(headers.subtracting(inputs.keys))) { first, _ in first }
        var state = Library(inputs: inputs, headers: inventory, objects: reusable.filter { unchanged.contains($0.key) })
        try await missing.async.forEach { source async throws(CompilerError) in
            let file = cache.appending(component: UUID().uuidString).appendingPathExtension("air")
            let flags = source == stamp ? arguments : arguments + moduleFlags
            let report = try await metal.run(flags + ["-c", source, "-o", file.filePath.string, "-MD", "-MF", "-"] + dependencyOptions)
            let headers = dependencies(report[...], excluding: excluded)
            let files = try fingerprints(headers.union([source]).union(settings), matching: snapshot)
            state.objects[source] = .init(file: file.lastPathComponent, headers: headers)
            state.inputs.merge(files) { first, _ in first }
            try manifest.save(state)
        }

        let compiled = sourceKeys.compactMap { state.objects[$0] }
        let dependenciesToHash = Set(compiled.lazy.flatMap(\.headers)).union(declared)
        state.inputs = try missing.isEmpty ? inputs.filter { dependenciesToHash.contains($0.key) } : fingerprints(dependenciesToHash, matching: state.inputs)
        state.linkInputs = compiled.map(\.file)
        let artifact = cache.appending(component: output.lastPathComponent)
        let existing = try existingDigest(artifact)
        switch previous {
        case let prior? where prior.linkInputs == state.linkInputs && existing != nil && prior.output == existing: state.output = prior.output
        default:
            let target = cache.appending(component: UUID().uuidString).appendingPathExtension(output.pathExtension)
            defer { _ = try? target.remove() }
            _ = try await metal.run(link + state.linkInputs.map { cache.appending(component: $0).filePath.string } + ["-o", target.filePath.string])
            state.output = try digest(target)
            try CompilerError.catching { try target.filePath.rename(to: artifact.filePath) }
        }
        switch state == previous {
        case true: ()
        case false:
            try manifest.save(state)
            let used = Set(state.linkInputs)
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

    private func textureModule(in store: URL, metal: Tool, identity: [String], flags: [String], module: [String], settings: [String], inputs: [String: Data]) async throws(CompilerError) -> [String] {
        let sources = module.map(resolved)
        let root = sources[0].deletingLastPathComponent().directoryPrefix
        let paths = sources.map { String($0.filePath.string.dropFirst(root.count)) }
        let name = "textures"
        let moduleCache = "Modules"
        func modules(in directory: String) -> [String] { ["-fmodules-validate-input-files-content", "-fmodules-cache-path=\(directory)"] }
        let emit = ["-Xclang", "-module-file-deps", "-Xclang", "-emit-module", "-Xclang", "-fmodule-name=\(name)", "-x", "metal", "-c", "-MD", "-MP", "-MF", "-"]
        let recipe = flags + modules(in: moduleCache) + emit + paths
        let key = fingerprint((identity + recipe).map { Data($0.utf8) } + settings.compactMap { inputs[$0] }).hexEncodedString()
        let folder = store.appending(path: "pcm/\(key)", directoryHint: .isDirectory)
        let pcm = folder.appending(component: name).appendingPathExtension("pcm")
        let moduleFlags = modules(in: folder.appending(component: moduleCache, directoryHint: .isDirectory).filePath.string)
        let lock = try await folder.lock("module.lock")
        defer { _ = try? lock.close() }
        let copies = paths.map { folder.appending(path: $0) }
        let manifest = pcm.appendingPathExtension("plist")
        let recorded: [String: Data]? = try manifest.cached()
        let reusable = try recorded.map { files throws(CompilerError) in try fingerprints([], tracking: Set(files.keys)) == files } ?? false
        switch reusable && pcm.exists && copies.allSatisfy(\.exists) {
        case true: ()
        case false:
            let staged = folder.appending(component: UUID().uuidString).appendingPathExtension("pcm")
            defer { _ = try? staged.remove() }
            try CompilerError.catching {
                try zip(sources, copies).forEach { source, copy in
                    try copy.deletingLastPathComponent().createDirectory()
                    try Data(contentsOf: source).write(to: copy, options: .atomic)
                }
            }
            let report = try await metal.run(flags + moduleFlags + emit + [copies[0].filePath.string, "-o", staged.filePath.string])
            let imported = dependencies(report[...], excluding: []).filter { $0.hasSuffix(".pcm") }
            let captured = try fingerprints(Set(settings).union(imported), matching: inputs)
            try CompilerError.catching { try staged.filePath.rename(to: pcm.filePath) }
            try manifest.save(captured.filter { imported.contains($0.key) })
        }
        return moduleFlags + ["-Xclang", "-fmodule-file=\(pcm.filePath.string)"]
    }

    private func dependencies(_ report: Substring, excluding prefixes: [String]) -> Set<String> {
        let escapedPath = /(\\*)\\([ \t])|\\([#:])|\$\$/
        let rules = report.split(whereSeparator: \.isNewline).dropFirst().filter { $0.hasSuffix(":") }
        let dependencies = rules.compactMap { rule -> String? in
            let path = rule.dropLast().replacing(escapedPath) { match -> String in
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
        let standardized = resolved(path).filePath.string
        let prefix = directory.directoryPrefix
        return standardized == directory.filePath.string ? "." : standardized.hasPrefix(prefix) ? String(standardized.dropFirst(prefix.count)) : standardized
    }

    private func resolved(_ path: String) -> URL { URL(filePath: path, relativeTo: directory).absoluteURL.standardizedFileURL }

    private func fingerprints(_ paths: Set<String>, tracking tracked: Set<String> = [], matching previous: [String: Data] = [:]) throws(CompilerError) -> [String: Data] {
        let entries = try paths.union(tracked).map { path throws(CompilerError) -> (String, Data)? in
            let file = resolved(path)
            return try paths.contains(path) ? (path, digest(file)) : existingDigest(file).map { (path, $0) }
        }
        let captured = Dictionary(uniqueKeysWithValues: entries.lazy.compactMap(\.self))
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
}
