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

    let driver: Data
    let invocation: Data
    let inputs: [String: Data]
    let headers: Set<String>
    let objects: [String: Object]
    let linkInputs: [UUID]
    let linkOptions: [String]
    let output: Data
}

private struct SharedObject: Codable, Sendable {
    let files: [String: Data]
    let air: Data

    static func restore(from folder: URL, source: String, inputs: [String: Data], to file: URL) -> Set<String>? {
        let hit = folder.versions.lazy.compactMap { url -> (URL, Self)? in
            let record = try? PropertyListDecoder().decode(Self.self, from: Data(contentsOf: url, options: .mappedIfSafe))
            return record.map { (url, $0) }
        }.first { _, stored in
            stored.files[source] != nil && stored.files.allSatisfy { inputs[$0.key] == $0.value }
        }
        return hit.flatMap { url, record in
            try? {
                try record.air.write(to: file)
                _ = try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path(percentEncoded: false))
                return Set(record.files.keys).subtracting([source])
            }()
        }
    }

    func save(in folder: URL) throws(CompilerError) {
        let manager = FileManager.default
        let key = fingerprint(files.sorted { lhs, rhs in lhs.key < rhs.key }.flatMap { path, digest in [Data(path.utf8), digest] })
        let url = folder.appending(component: key.hexEncodedString()).appendingPathExtension("plist")
        try CompilerError.catching {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try PropertyListEncoder().encode(self).write(to: url, options: .atomic)
        }
        folder.versions.dropFirst().forEach { try? manager.removeItem(at: $0) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func fingerprint(_ parts: [Data]) -> Data { Data(SHA256.hash(data: Data(parts.flatMap { part in SHA256.hash(data: part) }))) }

extension URL {
    fileprivate var resolvedURL: URL { resolvingSymlinksInPath().standardizedFileURL }
    fileprivate var directoryPrefix: String { filePath.string.hasSuffix("/") ? filePath.string : filePath.string + "/" }
    fileprivate var exists: Bool { FileManager.default.fileExists(atPath: filePath.string) }
    fileprivate var modified: Date? { (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }

    fileprivate var versions: [URL] {
        let files = try? FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)
        return (files ?? []).filter { $0.pathExtension == "plist" }.sorted { lhs, rhs in (lhs.modified ?? .distantPast) > (rhs.modified ?? .distantPast) }
    }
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

    private var cache: URL { output.deletingLastPathComponent().appending(component: "Objects", directoryHint: .isDirectory) }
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
        try CompilerError.catching { try manager.createDirectory(at: cache, withIntermediateDirectories: true) }
        let lock = try await lock(cache.appending(component: "Library.lock"))
        defer { _ = try? lock.close() }

        let manifest = cache.appending(component: "Library.plist")
        let previous = try? PropertyListDecoder().decode(Library.self, from: Data(contentsOf: manifest))
        let driver = try digest(Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
        let environment = ProcessInfo.processInfo.environment
        let developerDirectory = environment["DEVELOPER_DIR"].flatMap { directory in URL(filePath: directory).pathExtension == "xctoolchain" ? nil : directory }
        let toolEnvironment = Environment.inherit.updating(["SDKROOT": nil, "TOOLCHAINS": nil, "DEVELOPER_DIR": developerDirectory])
        let xcrun = Tool(executable: .name("xcrun"), environment: toolEnvironment, directory: directory.filePath)
        let queries = [["--find", "metal"], ["--show-sdk-path"], ["--show-sdk-build-version"], ["metal", "--version"], ["metal", "-print-resource-dir"]]
        let toolchain = try await queries.concurrentMap { query async throws(CompilerError) in try await xcrun.run(["--sdk", "macosx"] + query).trimmingCharacters(in: .whitespacesAndNewlines) }
        let metal = Tool(executable: .path(FilePath(toolchain[0])), environment: toolEnvironment.updating(["SDKROOT": toolchain[1]]), directory: xcrun.directory)
        let search = ["CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "MACOSX_DEPLOYMENT_TARGET"].compactMap { key in environment[key].map { "\(key)=\($0)" } }
        let debugInformation = environment["MTL_ENABLE_DEBUG_INFO"]
        let recordSources = debugInformation == "INCLUDE_SOURCE" ? ["-frecord-sources"] : []
        let debug = debugInformation == "YES" || !recordSources.isEmpty ? ["-gline-tables-only"] + recordSources : []
        let prefixMap = debug.isEmpty ? [] : ["-fdebug-prefix-map=\(directory.directoryPrefix)=/^checkout/"]
        let math = [
            (setting: "MTL_MATH_MODE", flag: "-fmetal-math-mode", values: ["RELAXED", "SAFE", "FAST"]),
            (setting: "MTL_MATH_FP32_FUNCTIONS", flag: "-fmetal-math-fp32-functions", values: ["PRECISE", "FAST"])
        ].compactMap { option in environment[option.setting].flatMap { option.values.contains($0) ? "\(option.flag)=\($0.lowercased())" : nil } }
        let optimization = environment["MTL_OPTIMIZATION_LEVEL"] == "s" ? ["-Os"] : []
        let common = portableOptions(options)
        let base = common + math + optimization
        let compile = base + debug
        let link = common + recordSources
        let settings = (configuration + module).map(portablePath)
        let shaderKeys = sources.map(portablePath)
        let stamp = portablePath(layout)
        let sourceKeys = shaderKeys + [stamp]
        let declared = Set(settings + sourceKeys)
        let headerKeys = Set(headers.lazy.map(portablePath))
        let inventory = headerKeys.union(shaderKeys)
        let tracked = Set(sourceKeys.lazy.flatMap { previous?.objects[$0]?.headers ?? [] })
        let inputs = try fingerprints(declared.union(tracked.filter { manager.fileExists(atPath: resolvedPath($0)) }))
        let settingsDigest = fingerprint(settings.compactMap { inputs[$0] })
        let identity = toolchain + search + (developerDirectory.map { ["DEVELOPER_DIR=\($0)"] } ?? [])
        let invocation = fingerprint([settingsDigest] + (identity + ["--"] + compile + ["--"] + settings).map { Data($0.utf8) })
        let prior = previous?.inputs ?? [:]
        let changed = Set(inputs.keys).union(prior.keys).filter { inputs[$0] != prior[$0] }
        let reusable = driver == previous?.driver && invocation == previous?.invocation ? previous?.objects ?? [:] : [:]
        let candidates = sourceKeys.filter { source in
            reusable[source].map { object in !changed.contains(source) && changed.isDisjoint(with: object.headers) && object.file(in: cache).exists } ?? false
        }
        let existing = try existingDigest(output)
        switch previous {
        case let state?
        where candidates.count == sourceKeys.count && state.headers == inventory && state.linkOptions == link && state.output == existing
            && state.linkInputs == sourceKeys.compactMap({ reusable[$0]?.id }):
            return
        default: ()
        }

        let baseDirectory = [environment["METAL_AIR_CACHE_DIR"], environment["CCHROOT"]].compactMap(\.self).first { !$0.isEmpty }
        let xdgCache = environment["XDG_CACHE_HOME"].flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
        let fallbackDirectory = xdgCache ?? manager.urls(for: .cachesDirectory, in: .userDomainMask).first ?? manager.temporaryDirectory
        let store = (baseDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? fallbackDirectory).appending(component: "metal-air", directoryHint: .isDirectory).resolvedURL
        let excluded = [URL(filePath: toolchain[4], directoryHint: .isDirectory).resolvedURL, store.appending(component: "pcm", directoryHint: .isDirectory)].map(\.directoryPrefix)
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
        let pending = cache.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try CompilerError.catching { try manager.createDirectory(at: pending, withIntermediateDirectories: false) }
        defer { _ = try? manager.removeItem(at: pending) }
        let pendingSources = sourceKeys.filter { !unchanged.contains($0) }
        let snapshot = try pendingSources.isEmpty ? inputs : inputs.merging(fingerprints(headerKeys.subtracting(inputs.keys))) { first, _ in first }
        let signature = fingerprint([invocation, Data(inventory.sorted().joined(separator: "\0").utf8)])
        let shared = store.appending(component: "air", directoryHint: .isDirectory)
        let locations = Dictionary(
            uniqueKeysWithValues: pendingSources.lazy.filter { $0 != stamp && FilePath($0).isRelative }.map { source in
                let key = fingerprint([signature, Data(source.utf8)]).hexEncodedString()
                return (source, shared.appending(path: "\(key.prefix(2))/\(key)", directoryHint: .isDirectory))
            })
        let width = max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
        let restored = await pendingSources.concurrentMap(maxConcurrent: width) { source -> Library.Object? in
            let id = UUID()
            let file = pending.appending(component: id.uuidString).appendingPathExtension("air")
            return locations[source].flatMap { SharedObject.restore(from: $0, source: source, inputs: snapshot, to: file) }.map { Library.Object(id: id, headers: $0) }
        }
        let hits = Dictionary(uniqueKeysWithValues: zip(pendingSources, restored).compactMap { source, object in object.map { (source, $0) } })
        let missing = pendingSources.filter { hits[$0] == nil }
        let rebuilt: [Library.Object]
        switch missing {
        case []: rebuilt = []
        default:
            let moduleFlags: [String] =
                switch scannedModule {
                case _ where missing == [stamp]: []
                case let flags?: flags
                case nil: try await textureModule(in: store, metal: metal, identity: identity, options: base, inputs: snapshot)
                }
            let arguments = compile + prefixMap
            let slots = store.appending(component: "places", directoryHint: .isDirectory)
            try CompilerError.catching { try manager.createDirectory(at: slots, withIntermediateDirectories: true) }
            rebuilt = try await missing.enumerated().concurrentMap(maxConcurrent: width) { index, source async throws(CompilerError) in
                let id = UUID()
                let file = pending.appending(component: id.uuidString).appendingPathExtension("air")
                let seat = try await self.lock(slots.appending(component: String(index % width)))
                defer { _ = try? seat.close() }
                let flags = source == stamp ? arguments : arguments + moduleFlags
                let report = try await metal.run(flags + ["-c", source, "-o", file.filePath.string, "-MD", "-MF", "-"] + dependencyOptions)
                return Library.Object(id: id, headers: dependencies(report[...], excluding: excluded))
            }
        }
        let cached = reusable.filter { unchanged.contains($0.key) }
        let members = cached.merging(hits) { _, new in new }.merging(zip(missing, rebuilt)) { _, new in new }
        let compiled = sourceKeys.compactMap { members[$0] }
        let dependenciesToHash = Set(compiled.lazy.flatMap(\.headers)).union(declared)
        let captured = previous?.objects == members ? inputs.filter { dependenciesToHash.contains($0.key) } : try fingerprints(dependenciesToHash)
        let modified = dependenciesToHash.filter { path in snapshot[path].map { $0 != captured[path] } ?? false }
        switch modified.sorted() {
        case []: ()
        case let paths: throw .modifiedInputs(paths)
        }

        let linkInputs = compiled.map(\.id)
        let outputDigest: Data
        switch previous {
        case let state? where state.linkInputs == linkInputs && state.linkOptions == link && state.output == existing: outputDigest = state.output
        default:
            let binaries = zip(sourceKeys, compiled).map { source, object in object.file(in: unchanged.contains(source) ? cache : pending) }
            let target = pending.appending(component: output.lastPathComponent)
            _ = try await metal.run(link + binaries.map(\.filePath.string) + ["-o", target.filePath.string])
            outputDigest = try CompilerError.catching {
                let library = try Data(contentsOf: target, options: .mappedIfSafe)
                try binaries.filter { $0.deletingLastPathComponent() == pending }.forEach { try manager.moveItem(at: $0, to: cache.appending(component: $0.lastPathComponent)) }
                try library.write(to: output, options: .atomic)
                return Data(SHA256.hash(data: library))
            }
        }

        let shareable = zip(missing, rebuilt).compactMap { source, object -> (URL, URL, [String: Data])? in
            locations[source].flatMap { folder in
                let paths = object.headers.union([source])
                let files = Dictionary(uniqueKeysWithValues: paths.lazy.filter { FilePath($0).isRelative }.compactMap { path in snapshot[path].map { (path, $0) } })
                return files.count == paths.count ? (folder, object.file(in: cache), files) : nil
            }
        }
        _ = try await shareable.concurrentMap(maxConcurrent: width) { folder, file, files async throws(CompilerError) in
            let air = try CompilerError.catching { try Data(contentsOf: file, options: .mappedIfSafe) }
            try SharedObject(files: files, air: air).save(in: folder)
        }
        let state = Library(driver: driver, invocation: invocation, inputs: captured, headers: inventory, objects: members, linkInputs: linkInputs, linkOptions: link, output: outputDigest)
        try CompilerError.catching {
            try PropertyListEncoder().encode(state).write(to: manifest, options: .atomic)
            let used = Set(compiled.lazy.map { $0.file(in: cache).lastPathComponent })
            try manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).filter { $0.pathExtension == "air" && !used.contains($0.lastPathComponent) }.forEach(manager.removeItem(at:))
        }
    }

    private func textureModule(in store: URL, metal: Tool, identity: [String], options: [String], inputs: [String: Data]) async throws(CompilerError) -> [String] {
        let search = ["-I", "-isystem", "-F"]
        let ignored = search + ["-mllvm"]
        let flags = options.enumerated().compactMap { index, argument in
            let path = index > 0 && ignored.contains(options[index - 1])
            return path || ignored.contains(where: argument.hasPrefix) ? nil : argument
        }
        let configuration = flags.enumerated().compactMap { index, argument in index > 0 && flags[index - 1] == "--config" ? argument : nil }
        let sources = module.map { URL(filePath: $0) }
        let dependencies = configuration + module.map(portablePath)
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
        let pathFlags = Set(["--config", "-I", "-isystem", "-F"])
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

    private func fingerprints(_ paths: Set<String>) throws(CompilerError) -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: paths.map { path throws(CompilerError) in (path, try digest(URL(filePath: resolvedPath(path)))) })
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
