internal import Concurrency
internal import CryptoKit
internal import Darwin
internal import Files
internal import Foundation
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

private enum CompilerError: LocalizedError {
    case underlying(any Error)
    case modifiedInputs([String])

    var errorDescription: String? {
        switch self {
        case .underlying(let error as Errno): error.description
        case .underlying(let error): error.localizedDescription
        case .modifiedInputs(let paths): "Metal inputs changed during compilation: \(paths.joined(separator: ", "))"
        }
    }

    static func catching<Value>(_ body: () throws(any Error) -> Value) throws(Self) -> Value { try Result(catching: body).mapError(Self.underlying).get() }
}

private struct Library: Codable, Equatable, Sendable {
    struct Probe: Codable, Equatable, Sendable {
        let stamp: Data
        let version: String
        let sdk: String
        let resources: String
    }

    struct Object: Codable, Equatable, Sendable {
        let id: UUID
        let headers: Set<String>

        func file(in directory: URL) -> URL { directory.appending(component: id.uuidString).appendingPathExtension("air") }
    }

    let driver: Data
    let probe: Probe?
    let invocation: [String]
    let inputs: [String: Data]
    let headers: Set<String>
    let objects: [String: Object]
    let linkInputs: [UUID]
    let linkOptions: [String]
    let output: Data
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalCompiler: Sendable {
    let output: URL
    let directory: URL
    let options: [String]
    let configuration: [String]
    let sources: [String]
    let headers: [String]

    private var cache: URL { output.deletingLastPathComponent().appending(component: "Objects", directoryHint: .isDirectory) }
    private var rootPath: String { directory.standardizedFileURL.path(percentEncoded: false) }

    static func main() async {
        let parts = CommandLine.arguments.dropFirst().split(separator: "--", maxSplits: 3, omittingEmptySubsequences: false)
        do {
            switch (parts.count, parts.first?.first, parts.first?.dropFirst().first) {
            case (4, let output?, let directory?) where !parts[2].isEmpty && Set(parts[2]).count == parts[2].count:
                let compiler = Self(
                    output: URL(filePath: output), directory: URL(filePath: directory, directoryHint: .isDirectory), options: Array(parts[0].dropFirst(2)), configuration: Array(parts[1]),
                    sources: Array(parts[2]), headers: Array(parts[3]))
                exit(try await compiler.build() ? EXIT_SUCCESS : EXIT_FAILURE)
            default: exit(EX_USAGE)
            }
        } catch {
            _ = Result { try FileHandle.standardError.write(contentsOf: Data("error: \(error.localizedDescription)\n".utf8)) }
            exit(EXIT_FAILURE)
        }
    }

    private func build() async throws(CompilerError) -> Bool {
        let manager = FileManager.default
        try CompilerError.catching { try manager.createDirectory(at: cache, withIntermediateDirectories: true) }
        let lock = try CompilerError.catching {
            try FileDescriptor.open(FilePath(cache.appending(component: "Library.lock").path(percentEncoded: false)), .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite)
        }
        defer { _ = try? lock.close() }
        do throws(Errno) { try await lock.lock(.exclusive) } catch { throw .underlying(error) }

        let manifest = cache.appending(component: "Library.plist")
        let previous = try? PropertyListDecoder().decode(Library.self, from: Data(contentsOf: manifest))
        let driver = try digest(Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
        let environment = ProcessInfo.processInfo.environment
        let developerDirectory = environment["DEVELOPER_DIR"].flatMap { directory in URL(filePath: directory).pathExtension == "xctoolchain" ? nil : directory }
        let toolEnvironment = Environment.inherit.updating(["SDKROOT": nil, "TOOLCHAINS": nil, "DEVELOPER_DIR": developerDirectory])
        return switch try await resolveProbe(previous: previous?.probe, developerDirectory: developerDirectory, environment: toolEnvironment) {
        case let resolved?:
            try await { () async throws(CompilerError) -> Bool in
                let search = ["CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "MACOSX_DEPLOYMENT_TARGET"].compactMap { key in environment[key].map { "\(key)=\($0)" } }
                let debugInformation = environment["MTL_ENABLE_DEBUG_INFO"]
                let recordSources = debugInformation == "INCLUDE_SOURCE" ? ["-frecord-sources"] : []
                let debug = debugInformation == "YES" || !recordSources.isEmpty ? ["-gline-tables-only"] + recordSources : []
                let checkoutIdentity = debug.isEmpty ? [] : [rootPath]
                let toolchain = [resolved.version, resolved.sdk, resolved.resources] + checkoutIdentity + search + (developerDirectory.map { ["DEVELOPER_DIR=\($0)"] } ?? [])
                let math = [
                    (setting: "MTL_MATH_MODE", flag: "-fmetal-math-mode", values: ["RELAXED", "SAFE", "FAST"]),
                    (setting: "MTL_MATH_FP32_FUNCTIONS", flag: "-fmetal-math-fp32-functions", values: ["PRECISE", "FAST"])
                ].compactMap { option in environment[option.setting].flatMap { option.values.contains($0) ? "\(option.flag)=\($0.lowercased())" : nil } }
                let optimization = environment["MTL_OPTIMIZATION_LEVEL"] == "s" ? ["-Os"] : []
                let compile = portableOptions(options + math + optimization + debug)
                let link = portableOptions(options + recordSources)
                return try await assemble(
                    from: previous, driver: driver, probe: resolved.cached, invocation: toolchain + ["--"] + compile + ["--"] + configuration.map(portablePath),
                    resources: resolved.resources, compiling: compile, linking: link, environment: toolEnvironment, manifest: manifest)
            }()
        case nil: false
        }
    }

    private func resolveProbe(
        previous: Library.Probe?, developerDirectory: String?, environment: Environment
    ) async throws(CompilerError) -> (version: String, sdk: String, resources: String, cached: Library.Probe?)? {
        let stamp = sdkStamp(developerDirectory: developerDirectory)
        switch (previous, stamp) {
        case (let cached?, let currentStamp?) where cached.stamp == currentStamp && FileManager.default.fileExists(atPath: cached.resources):
            let versionProbe = try await invoke(["metal", "--version"], environment: environment)
            try emit(versionProbe.diagnostics)
            return switch versionProbe.output {
            case let version? where version == cached.version: (version, cached.sdk, cached.resources, cached)
            case let version?:
                try await { () async throws(CompilerError) -> (version: String, sdk: String, resources: String, cached: Library.Probe?)? in
                    let remainder = try await [["--show-sdk-build-version"], ["metal", "-print-resource-dir"]].concurrentMap { arguments async throws(CompilerError) in
                        try await invoke(arguments, environment: environment)
                    }
                    try emit(remainder.map(\.diagnostics).joined())
                    return switch (remainder[0].output, remainder[1].output?.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    case (let sdk?, let resources?) where !resources.isEmpty:
                        {
                            let normalized = URL(filePath: resources).standardizedFileURL.path(percentEncoded: false)
                            return (version, sdk, normalized, Library.Probe(stamp: currentStamp, version: version, sdk: sdk, resources: normalized))
                        }()
                    default: nil
                    }
                }()
            case nil: nil
            }
        default:
            let probes = try await [["metal", "--version"], ["--show-sdk-build-version"], ["metal", "-print-resource-dir"]].concurrentMap { arguments async throws(CompilerError) in
                try await invoke(arguments, environment: environment)
            }
            try emit(probes.map(\.diagnostics).joined())
            return switch (probes[0].output, probes[1].output, probes[2].output?.trimmingCharacters(in: .whitespacesAndNewlines)) {
            case (let version?, let sdk?, let resources?) where !resources.isEmpty:
                {
                    let normalized = URL(filePath: resources).standardizedFileURL.path(percentEncoded: false)
                    let cached = stamp.map { Library.Probe(stamp: $0, version: version, sdk: sdk, resources: normalized) }
                    return (version, sdk, normalized, cached)
                }()
            default: nil
            }
        }
    }

    private func sdkStamp(developerDirectory: String?) -> Data? {
        let root = developerDirectory ?? (try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link"))
        return root.flatMap { developer -> Data? in
            let developerURL = URL(filePath: developer, directoryHint: .isDirectory).resolvingSymlinksInPath().standardizedFileURL
            let versionURL = developerURL.deletingLastPathComponent().appending(component: "version.plist")
            let sdkURL = developerURL.appending(path: "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk", directoryHint: .isDirectory).resolvingSymlinksInPath().standardizedFileURL
            let settingsURL = sdkURL.appending(component: "SDKSettings.plist")
            let systemVersionURL = sdkURL.appending(path: "System/Library/CoreServices/SystemVersion.plist")
            return switch (try? Data(contentsOf: versionURL, options: .mappedIfSafe), try? Data(contentsOf: settingsURL, options: .mappedIfSafe)) {
            case (let versionData?, let settingsData?):
                {
                    let systemVersion = (try? Data(contentsOf: systemVersionURL, options: .mappedIfSafe)).map { Data([1]) + $0 } ?? Data([0])
                    let parts = [Data(developerURL.path(percentEncoded: false).utf8), versionData, Data(sdkURL.path(percentEncoded: false).utf8), settingsData, systemVersion]
                    return Data(SHA256.hash(data: Data(parts.flatMap { part in SHA256.hash(data: part) })))
                }()
            default: nil
            }
        }
    }

    private func assemble(
        from previous: Library?, driver: Data, probe: Library.Probe?, invocation: [String], resources: String, compiling compile: [String], linking link: [String],
        environment: Environment, manifest: URL
    ) async throws(CompilerError) -> Bool {
        let manager = FileManager.default
        let configurationKeys = configuration.map(portablePath)
        let sourceKeys = sources.map(portablePath)
        let declared = Set(configurationKeys + sourceKeys)
        let tracked = Set(sourceKeys.flatMap { previous?.objects[$0]?.headers ?? [] })
        let inputs = try fingerprints(declared.union(tracked.filter { manager.fileExists(atPath: resolvedPath($0)) }))
        let prior = previous?.inputs ?? [:]
        let changed = Set(inputs.keys).union(prior.keys).filter { inputs[$0] != prior[$0] }
        let reusable = driver == previous?.driver && invocation == previous?.invocation && changed.isDisjoint(with: configurationKeys) ? previous?.objects ?? [:] : [:]
        let declaredHeaders = Set(headers.map(portablePath))
        let candidates = sourceKeys.filter { source in
            reusable[source].map { object in !changed.contains(source) && changed.isDisjoint(with: object.headers) && manager.fileExists(atPath: object.file(in: cache).path(percentEncoded: false)) }
                ?? false
        }
        let dependencyOptions = ["-MP", "-MT", "shader"]
        let unchanged: Set<String>
        switch (declaredHeaders.isSubset(of: previous?.headers ?? []), candidates.isEmpty) {
        case (false, false):
            let report = try await invoke(["metal"] + compile + ["-M", "-MG"] + dependencyOptions + candidates, environment: environment)
            try emit(report.diagnostics)
            let entries = report.output?.split(separator: /(?m)^shader:/).map { dependencies($0, excluding: resources) } ?? []
            let matching = zip(candidates, entries).compactMap { source, headers in reusable[source]?.headers == headers ? source : nil }
            unchanged = entries.count == candidates.count ? Set(matching) : []
        default: unchanged = Set(candidates)
        }

        let existing = try existingDigest(output)
        switch previous {
        case let state?
        where unchanged.count == sourceKeys.count && state.headers == declaredHeaders && state.linkOptions == link && state.output == existing
            && state.linkInputs == sourceKeys.compactMap({ reusable[$0]?.id }) && state.probe == probe:
            return true
        default: ()
        }

        let pending = cache.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try CompilerError.catching { try manager.createDirectory(at: pending, withIntermediateDirectories: false) }
        defer { _ = try? manager.removeItem(at: pending) }
        let pendingSources = sourceKeys.filter { !unchanged.contains($0) }
        let objects = try await pendingSources.concurrentMap { source async throws(CompilerError) -> (object: Library.Object?, diagnostics: String) in
            let id = UUID()
            let file = pending.appending(component: id.uuidString).appendingPathExtension("air")
            let arguments = ["metal"] + compile + ["-c", source, "-o", file.path(percentEncoded: false), "-MD", "-MF", "-"] + dependencyOptions
            let result = try await invoke(arguments, environment: environment)
            return (result.output.map { Library.Object(id: id, headers: dependencies($0[...], excluding: resources)) }, result.diagnostics)
        }
        try emit(objects.map(\.diagnostics).joined())
        let rebuilt = objects.compactMap(\.object)
        switch rebuilt.count {
        case pendingSources.count: ()
        default: return false
        }

        let cached = reusable.filter { unchanged.contains($0.key) }
        let members = cached.merging(zip(pendingSources, rebuilt)) { _, new in new }
        let compiled = sourceKeys.compactMap { members[$0] }
        let dependenciesToHash = Set(compiled.flatMap(\.headers)).union(declared)
        let captured = previous?.objects == members ? inputs.filter { dependenciesToHash.contains($0.key) } : try fingerprints(dependenciesToHash)
        switch dependenciesToHash.filter({ path in inputs[path].map { $0 != captured[path] } ?? false }).sorted() {
        case []: ()
        case let changed: throw .modifiedInputs(changed)
        }
        let linkInputs = compiled.map(\.id)
        let signature: Data
        switch previous {
        case let state? where state.linkInputs == linkInputs && state.linkOptions == link && state.output == existing: signature = state.output
        default:
            let binaries = zip(sourceKeys, compiled).map { source, object in object.file(in: reusable[source]?.id == object.id ? cache : pending) }
            let target = pending.appending(component: output.lastPathComponent)
            let linked = try await invoke(["metal"] + link + binaries.map { $0.path(percentEncoded: false) } + ["-o", target.path(percentEncoded: false)], environment: environment)
            try emit(linked.diagnostics)
            switch linked.output {
            case .some:
                signature = try CompilerError.catching {
                    let library = try Data(contentsOf: target, options: .mappedIfSafe)
                    try binaries.filter { $0.deletingLastPathComponent() == pending }.forEach { try manager.moveItem(at: $0, to: cache.appending(component: $0.lastPathComponent)) }
                    try library.write(to: output, options: .atomic)
                    return Data(SHA256.hash(data: library))
                }
            case nil: return false
            }
        }
        let state = Library(
            driver: driver, probe: probe, invocation: invocation, inputs: captured, headers: declaredHeaders, objects: members, linkInputs: linkInputs, linkOptions: link, output: signature)
        switch previous {
        case state: ()
        default:
            try CompilerError.catching {
                try PropertyListEncoder().encode(state).write(to: manifest, options: .atomic)
                let used = Set(compiled.map { $0.file(in: cache).lastPathComponent })
                try manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).filter { $0.pathExtension == "air" && !used.contains($0.lastPathComponent) }.forEach(
                    manager.removeItem(at:))
            }
        }
        return true
    }

    private func dependencies(_ report: Substring, excluding resources: String) -> Set<String> {
        let escapedPath = /(\\*)\\([ \t])|\\([#:])|\$\$/
        let resourcePrefix = resources + "/"
        let rules = report.split(separator: "\n\n").dropFirst()
        let dependencies = rules.compactMap { rule -> String? in
            let target = rule.trimmingCharacters(in: .newlines).dropLast()
            let path = target.replacing(escapedPath) { match -> String in
                let preceding = (match.output.1?.count ?? 0) / 2
                let literal: Substring = match.output.2 ?? match.output.3 ?? "$"
                return String(repeating: "\\", count: preceding) + String(literal)
            }
            let absolute = URL(filePath: String(path), relativeTo: directory).absoluteURL.standardizedFileURL.path(percentEncoded: false)
            return absolute.hasPrefix(resourcePrefix) ? nil : portablePath(absolute)
        }
        return Set(dependencies)
    }

    private func portablePath(_ path: String) -> String {
        let standardized = resolvedPath(path)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return standardized == rootPath ? "." : standardized.hasPrefix(prefix) ? String(standardized.dropFirst(prefix.count)) : standardized
    }

    private func resolvedPath(_ path: String) -> String { URL(filePath: path, relativeTo: directory).absoluteURL.standardizedFileURL.path(percentEncoded: false) }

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
        do {
            return Data(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw .underlying(error)
        }
    }

    private func digest(_ url: URL) throws(CompilerError) -> Data { try CompilerError.catching { Data(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))) } }

    private func emit(_ diagnostics: String) throws(CompilerError) { try CompilerError.catching { try FileHandle.standardError.write(contentsOf: Data(diagnostics.utf8)) } }

    private func invoke(_ arguments: [String], environment: Environment) async throws(CompilerError) -> (output: String?, diagnostics: String) {
        let result = try await Result { () async throws(any Error) in
            try await Subprocess.run(
                .name("xcrun"), arguments: Arguments(["--sdk", "macosx"] + arguments), environment: environment, workingDirectory: .init(directory.path(percentEncoded: false)),
                output: .string(limit: .max), error: .string(limit: .max))
        }.mapError(CompilerError.underlying).get()
        return (result.terminationStatus.isSuccess ? result.standardOutput : nil, result.standardError)
    }
}
