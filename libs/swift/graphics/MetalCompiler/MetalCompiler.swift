internal import Concurrency
internal import CryptoKit
internal import Darwin
internal import Files
internal import Foundation
internal import Subprocess
internal import Synchronization
internal import System

// --- [VALUES] --------------------------------------------------------------------------

private let sharedVersionLimit = 6
private let validatedModulesFlag = "-fmodules-validate-input-files-content"
private let checkoutPrefix = "/^checkout"
private let texturesModuleMap = """
    module textures {
        header "textures.h"
    }
    """
private let texturesHeader = """
    #pragma once
    #include <metal_stdlib>

    template <typename... Texture>
    constexpr constant bool instantiated = ((sizeof(Texture) > 0) && ...);

    template <typename Value, metal::memory_coherence Coherence, metal::access... Access>
    constexpr constant bool instantiated_accesses =
        instantiated<metal::texture2d<Value, Access, Coherence>..., metal::texture2d_array<Value, Access, Coherence>..., metal::texture3d<Value, Access, Coherence>...>;

    template <metal::memory_coherence Coherence, typename... Value>
    constexpr constant bool instantiated_values = (instantiated_accesses<Value, Coherence, metal::access::sample, metal::access::read, metal::access::write, metal::access::read_write> && ...);

    static_assert(instantiated_values<metal::memory_coherence_threadgroup, float, half, uint> && instantiated_values<metal::memory_coherence_device, float, half, uint>);
    """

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
        let sdkPath: String
        let resources: String
        let metal: String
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

private struct SharedRecord: Codable, Equatable, Sendable {
    let files: [String: String]
}

private struct ShareTarget: Sendable {
    let folder: URL
    let source: String
    let air: URL
}

private struct BuiltUnit: Sendable {
    let object: Library.Object
    let share: ShareTarget?
}

private final class DigestCache: Sendable {
    private let entries: Mutex<[String: String]>

    init(_ initial: [String: String]) { entries = Mutex(initial) }

    func hex(for path: String, resolved: String) -> String? {
        switch entries.withLock({ $0[path] }) {
        case let found?: return found
        case nil:
            let computed = (try? Data(contentsOf: URL(filePath: resolved), options: .mappedIfSafe)).map { MetalCompiler.hex(Data(SHA256.hash(data: $0))) }
            _ = computed.map { value in entries.withLock { $0[path] = value } }
            return computed
        }
    }
}

private struct ResolvedToolchain: Sendable {
    let version: String
    let sdk: String
    let sdkPath: String
    let resources: String
    let metal: String
    let cached: Library.Probe?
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
    private var rootPath: String { directory.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false) }
    private var concurrency: Int { max(1, ProcessInfo.processInfo.activeProcessorCount / 2) }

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

    private func sharedRoot(environment: [String: String]) -> URL {
        let base: URL =
            switch environment["METAL_AIR_CACHE_DIR"] {
            case let path? where !path.isEmpty: URL(filePath: path, directoryHint: .isDirectory)
            default:
                {
                    let temporary = URL.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
                    let siblingCache = temporary.deletingLastPathComponent().appending(component: "C", directoryHint: .isDirectory)
                    let hasSiblingCache = temporary.lastPathComponent == "T" && (try? FileManager.default.attributesOfItem(atPath: siblingCache.path(percentEncoded: false))) != nil
                    return hasSiblingCache ? siblingCache : URL(filePath: "/private/var/tmp", directoryHint: .isDirectory)
                }()
            }
        return base.appending(component: "metal-air", directoryHint: .isDirectory).resolvingSymlinksInPath().standardizedFileURL
    }

    private func build() async throws(CompilerError) -> Bool {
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
        let store = sharedRoot(environment: environment)
        return switch try await resolveProbe(previous: previous?.probe, developerDirectory: developerDirectory, environment: toolEnvironment) {
        case let resolved?:
            try await { () async throws(CompilerError) -> Bool in
                let search = ["CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "MACOSX_DEPLOYMENT_TARGET"].compactMap { key in environment[key].map { "\(key)=\($0)" } }
                let debugInformation = environment["MTL_ENABLE_DEBUG_INFO"]
                let recordSources = debugInformation == "INCLUDE_SOURCE" ? ["-frecord-sources"] : []
                let debug = debugInformation == "YES" || !recordSources.isEmpty ? ["-gline-tables-only"] + recordSources : []
                let prefixMapKey = debug.isEmpty ? [] : ["-fdebug-prefix-map=\(checkoutPrefix)"]
                let prefixMapFlag = debug.isEmpty ? [] : ["-fdebug-prefix-map=\(rootPath)=\(checkoutPrefix)"]
                let toolchain = [resolved.version, resolved.sdk, resolved.resources] + search + (developerDirectory.map { ["DEVELOPER_DIR=\($0)"] } ?? [])
                let math = [
                    (setting: "MTL_MATH_MODE", flag: "-fmetal-math-mode", values: ["RELAXED", "SAFE", "FAST"]),
                    (setting: "MTL_MATH_FP32_FUNCTIONS", flag: "-fmetal-math-fp32-functions", values: ["PRECISE", "FAST"])
                ].compactMap { option in environment[option.setting].flatMap { option.values.contains($0) ? "\(option.flag)=\($0.lowercased())" : nil } }
                let optimization = environment["MTL_OPTIMIZATION_LEVEL"] == "s" ? ["-Os"] : []
                let baseCompile = portableOptions(options + math + optimization)
                let compileKey = baseCompile + debug + prefixMapKey
                let compileArgs = baseCompile + debug + prefixMapFlag
                let link = portableOptions(options + recordSources)
                return try await assemble(
                    from: previous, driver: driver, resolved: resolved, store: store, toolchain: toolchain,
                    invocation: toolchain + ["--"] + compileKey + ["--"] + configuration.map(portablePath), baseCompile: baseCompile, compileKey: compileKey, compileArgs: compileArgs,
                    linking: link, environment: toolEnvironment, manifest: manifest)
            }()
        case nil: false
        }
    }

    private func resolveProbe(previous: Library.Probe?, developerDirectory: String?, environment: Environment) async throws(CompilerError) -> ResolvedToolchain? {
        let stamp = sdkStamp(developerDirectory: developerDirectory)
        let manager = FileManager.default
        switch (try await xcrun(["metal", "--version"], environment: environment), previous) {
        case (let version?, let cached?)
        where cached.stamp == stamp && cached.version == version && manager.fileExists(atPath: cached.resources) && manager.fileExists(atPath: cached.metal)
            && manager.fileExists(atPath: cached.sdkPath):
            return ResolvedToolchain(version: version, sdk: cached.sdk, sdkPath: cached.sdkPath, resources: cached.resources, metal: cached.metal, cached: cached)
        case (let version?, _):
            let described = try await [
                ["--show-sdk-build-version"], ["--show-sdk-path"], ["metal", "-print-resource-dir"], ["--find", "metal"]
            ].concurrentMap(maxConcurrent: 4) { arguments async throws(CompilerError) in try await xcrun(arguments, environment: environment) }
            let trimmed = described.map { value in value?.trimmingCharacters(in: .whitespacesAndNewlines) }
            return switch (trimmed[0], trimmed[1], trimmed[2], trimmed[3]) {
            case (let sdk?, let sdkPath?, let resources?, let metal?) where !sdkPath.isEmpty && !resources.isEmpty && !metal.isEmpty:
                {
                    let normalizedResources = URL(filePath: resources).resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
                    let normalizedSDK = URL(filePath: sdkPath).resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
                    let normalizedMetal = URL(filePath: metal).resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
                    let cached = stamp.map { Library.Probe(stamp: $0, version: version, sdk: sdk, sdkPath: normalizedSDK, resources: normalizedResources, metal: normalizedMetal) }
                    return ResolvedToolchain(version: version, sdk: sdk, sdkPath: normalizedSDK, resources: normalizedResources, metal: normalizedMetal, cached: cached)
                }()
            default: nil
            }
        case (nil, _): return nil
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
        from previous: Library?, driver: Data, resolved: ResolvedToolchain, store: URL, toolchain: [String], invocation: [String], baseCompile: [String], compileKey: [String],
        compileArgs: [String], linking link: [String], environment: Environment, manifest: URL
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
        let pcmDirectory = store.appending(component: "pcm", directoryHint: .isDirectory).resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        let excludedPrefixes = [Self.directoryPrefix(resolved.resources), Self.directoryPrefix(pcmDirectory)]
        let unchanged: Set<String>
        switch (declaredHeaders.isSubset(of: previous?.headers ?? []), candidates.isEmpty) {
        case (false, false):
            let report = try await runMetal(resolved, arguments: compileArgs + ["-M", "-MG"] + dependencyOptions + candidates, environment: environment)
            let entries = report?.split(separator: /(?m)^shader:/).map { dependencies($0, excluding: excludedPrefixes) } ?? []
            let matching = zip(candidates, entries).compactMap { source, headers in reusable[source]?.headers == headers ? source : nil }
            unchanged = entries.count == candidates.count ? Set(matching) : []
        default: unchanged = Set(candidates)
        }

        let existing = try existingDigest(output)
        switch previous {
        case let state?
        where unchanged.count == sourceKeys.count && state.headers == declaredHeaders && state.linkOptions == link && state.output == existing
            && state.linkInputs == sourceKeys.compactMap({ reusable[$0]?.id }) && state.probe == resolved.cached:
            return true
        default: ()
        }

        let pending = cache.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try CompilerError.catching { try manager.createDirectory(at: pending, withIntermediateDirectories: false) }
        defer { _ = try? manager.removeItem(at: pending) }
        let pendingSources = sourceKeys.filter { !unchanged.contains($0) }
        let ids = pendingSources.map { _ in UUID() }
        let hexCache = DigestCache(inputs.mapValues(Self.hex))
        let configHashes = try Self.configPaths(in: baseCompile).map { path throws(CompilerError) in try Self.hex(digest(URL(filePath: resolvedPath(path)))) }
        let moduleFlags =
            pendingSources.isEmpty
            ? [] : try await prepareTexturesModule(resolved: resolved, store: store, toolchain: toolchain, baseCompile: baseCompile, configHashes: configHashes, environment: environment)
        let placesDirectory = store.appending(component: "places", directoryHint: .isDirectory)
        try CompilerError.catching { try manager.createDirectory(at: placesDirectory, withIntermediateDirectories: true) }

        let compileStarted = Date()
        let work: [(id: UUID, source: String)] = Array(zip(ids, pendingSources))
        let built: [BuiltUnit?] = try await work.concurrentMap(maxConcurrent: concurrency) { item async throws(CompilerError) -> BuiltUnit? in
            try await compileUnit(
                id: item.id, source: item.source, pending: pending, store: store, placesDirectory: placesDirectory, resolved: resolved, toolchain: toolchain, compileKey: compileKey,
                configHashes: configHashes, compileArgs: compileArgs, moduleFlags: moduleFlags, dependencyOptions: dependencyOptions, excludedPrefixes: excludedPrefixes, environment: environment,
                hexCache: hexCache)
        }
        let finished: [BuiltUnit] = built.compactMap(\.self)
        let rebuilt: [Library.Object] = finished.map(\.object)

        switch rebuilt.count {
        case pendingSources.count: ()
        default: return false
        }

        let cached = reusable.filter { unchanged.contains($0.key) }
        let members = cached.merging(zip(pendingSources, rebuilt)) { _, new in new }
        let compiled = sourceKeys.compactMap { members[$0] }
        let dependenciesToHash = Set(compiled.flatMap(\.headers)).union(declared)
        let captured = previous?.objects == members ? inputs.filter { dependenciesToHash.contains($0.key) } : try fingerprints(dependenciesToHash)
        let modifiedInputs = dependenciesToHash.filter { path in inputs[path].map { $0 != captured[path] } ?? false }.sorted()
        switch modifiedInputs {
        case []: ()
        case let changed: throw .modifiedInputs(changed)
        }
        let verifiedHex = DigestCache(captured.mapValues(Self.hex))
        let freshDiscovery = dependenciesToHash.filter { path in inputs[path] == nil }.allSatisfy { path in
            let modified = (try? URL(filePath: resolvedPath(path)).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture
            return modified < compileStarted
        }
        let publishable = freshDiscovery ? finished.compactMap { unit in unit.share.map { share in (share, unit.object.headers) } } : []
        _ = try await publishable.concurrentMap(maxConcurrent: concurrency) { share, usedHeaders async throws(CompilerError) in
            try await storeShared(in: share.folder, air: share.air, source: share.source, headers: usedHeaders, hexCache: verifiedHex)
        }
        let linkInputs = compiled.map(\.id)
        let signature: Data
        switch previous {
        case let state? where state.linkInputs == linkInputs && state.linkOptions == link && state.output == existing: signature = state.output
        default:
            let binaries = zip(sourceKeys, compiled).map { source, object in object.file(in: reusable[source]?.id == object.id ? cache : pending) }
            let target = pending.appending(component: output.lastPathComponent)
            let linked = link + binaries.map { $0.path(percentEncoded: false) } + ["-o", target.path(percentEncoded: false)]
            switch try await runMetal(resolved, arguments: linked, environment: environment) {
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
            driver: driver, probe: resolved.cached, invocation: invocation, inputs: captured, headers: declaredHeaders, objects: members, linkInputs: linkInputs, linkOptions: link, output: signature)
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

    // --- [SHARED_CACHE]

    private func compileUnit(
        id: UUID, source: String, pending: URL, store: URL, placesDirectory: URL, resolved: ResolvedToolchain, toolchain: [String], compileKey: [String], configHashes: [String],
        compileArgs: [String], moduleFlags: [String], dependencyOptions: [String], excludedPrefixes: [String], environment: Environment, hexCache: DigestCache
    ) async throws(CompilerError) -> BuiltUnit? {
        let airURL = pending.appending(component: id.uuidString).appendingPathExtension("air")
        let isShareable = !source.hasPrefix("/")
        let keyParts: [String] = toolchain + ["--"] + compileKey + ["--"] + configHashes + ["--", source]
        let entryFolder = isShareable ? Self.airFolder(in: store, key: Self.hashKey(keyParts)) : nil
        return switch entryFolder.flatMap({ folder in recallShared(in: folder, to: airURL, source: source, hexCache: hexCache) }) {
        case let restoredHeaders?: BuiltUnit(object: Library.Object(id: id, headers: restoredHeaders), share: nil)
        case nil:
            try await compileUnitUncached(
                id: id, source: source, airURL: airURL, isShareable: isShareable, entryFolder: entryFolder, placesDirectory: placesDirectory, resolved: resolved, compileArgs: compileArgs,
                moduleFlags: moduleFlags, dependencyOptions: dependencyOptions, excludedPrefixes: excludedPrefixes, environment: environment)
        }
    }

    private func compileUnitUncached(
        id: UUID, source: String, airURL: URL, isShareable: Bool, entryFolder: URL?, placesDirectory: URL, resolved: ResolvedToolchain, compileArgs: [String], moduleFlags: [String],
        dependencyOptions: [String], excludedPrefixes: [String], environment: Environment
    ) async throws(CompilerError) -> BuiltUnit? {
        let command: [String] = compileArgs + moduleFlags + ["-c", source, "-o", airURL.path(percentEncoded: false), "-MD", "-MF", "-"] + dependencyOptions
        let report = try await withSeat(in: placesDirectory) { () async throws(CompilerError) in try await runMetal(resolved, arguments: command, environment: environment) }
        return report.map { text in
            let usedHeaders = dependencies(text[...], excluding: excludedPrefixes)
            let shareableHeaders = isShareable && usedHeaders.allSatisfy { !$0.hasPrefix("/") }
            let share = shareableHeaders ? entryFolder.map { folder in ShareTarget(folder: folder, source: source, air: airURL) } : nil
            return BuiltUnit(object: Library.Object(id: id, headers: usedHeaders), share: share)
        }
    }

    private func prepareTexturesModule(
        resolved: ResolvedToolchain, store: URL, toolchain: [String], baseCompile: [String], configHashes: [String], environment: Environment
    ) async throws(CompilerError) -> [String] {
        let manager = FileManager.default
        let pcmDirectory = store.appending(component: "pcm", directoryHint: .isDirectory)
        let moduleDirectory = pcmDirectory.appending(component: "module", directoryHint: .isDirectory)
        try CompilerError.catching { try manager.createDirectory(at: moduleDirectory, withIntermediateDirectories: true) }
        let moduleMapURL = moduleDirectory.appending(component: "module.modulemap")
        let headerURL = moduleDirectory.appending(component: "textures.h")
        let nonSearch = Self.nonSearchOptions(baseCompile)
        let key = Self.hashKey(toolchain + ["--"] + nonSearch.sorted() + ["--"] + configHashes + ["--", texturesModuleMap, texturesHeader])
        let pcmURL = pcmDirectory.appending(component: key).appendingPathExtension("pcm")
        let existingPCM = { (try? manager.attributesOfItem(atPath: pcmURL.path(percentEncoded: false))) != nil }
        let ready: Bool =
            switch existingPCM() {
            case true: true
            case false:
                try await { () async throws(CompilerError) -> Bool in
                    let guardLock = try await lock(pcmDirectory.appending(component: "\(key).lock"))
                    defer { _ = try? guardLock.close() }
                    return switch existingPCM() {
                    case true: true
                    case false:
                        try await { () async throws(CompilerError) -> Bool in
                            try Self.writeIfDifferent(Data(texturesModuleMap.utf8), to: moduleMapURL)
                            try Self.writeIfDifferent(Data(texturesHeader.utf8), to: headerURL)
                            let staged = pcmDirectory.appending(component: "\(key)-\(UUID().uuidString).pcm")
                            defer { _ = try? manager.removeItem(at: staged) }
                            let arguments =
                                nonSearch + [validatedModulesFlag, "-Xclang", "-emit-module", "-Xclang", "-fmodule-name=textures", "-x", "metal", "-c", moduleMapURL.path(percentEncoded: false), "-o",
                                    staged.path(percentEncoded: false)]
                            return switch try await runMetal(resolved, arguments: arguments, environment: environment, suppressStderr: true) {
                            case .some:
                                (try? {
                                    _ = try? manager.removeItem(at: pcmURL)
                                    try manager.moveItem(at: staged, to: pcmURL)
                                    return true
                                }()) ?? existingPCM()
                            case nil: false
                            }
                        }()
                    }
                }()
            }
        return ready ? [validatedModulesFlag, "-Xclang", "-fmodule-file=\(pcmURL.path(percentEncoded: false))"] : []
    }

    private func recallShared(in folder: URL, to destination: URL, source: String, hexCache: DigestCache) -> Set<String>? {
        let manager = FileManager.default
        let records = ((try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
        let matched = records.compactMap { recordURL -> (air: URL, headers: Set<String>)? in
            let airURL = recordURL.deletingPathExtension().appendingPathExtension("air")
            let decoded = (try? Data(contentsOf: recordURL)).flatMap { try? JSONDecoder().decode(SharedRecord.self, from: $0) }
            return switch (decoded, manager.fileExists(atPath: airURL.path(percentEncoded: false))) {
            case (let record?, true) where record.files.allSatisfy { file, expected in hexCache.hex(for: file, resolved: resolvedPath(file)) == expected }:
                (air: airURL, headers: Set(record.files.keys).subtracting([source]))
            default: nil
            }
        }.first
        return matched.flatMap { hit in
            let copied = (try? {
                try manager.copyItem(at: hit.air, to: destination)
                let now = Date()
                _ = try? manager.setAttributes([.modificationDate: now], ofItemAtPath: hit.air.deletingPathExtension().appendingPathExtension("json").path(percentEncoded: false))
                return true
            }()) ?? false
            return copied ? hit.headers : nil
        }
    }

    private func storeShared(in folder: URL, air: URL, source: String, headers: Set<String>, hexCache: DigestCache) async throws(CompilerError) {
        let manager = FileManager.default
        try CompilerError.catching { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        let allFiles = headers.union([source])
        let pairs: [(String, String)] = allFiles.compactMap { path in hexCache.hex(for: path, resolved: resolvedPath(path)).map { (path, $0) } }
        switch pairs.count == allFiles.count {
        case false: ()
        case true:
            let fileMap = Dictionary(uniqueKeysWithValues: pairs)
            let sortedPairs = fileMap.sorted { lhs, rhs in lhs.key < rhs.key }
            let keyParts: [String] = sortedPairs.flatMap { pair in [pair.key, pair.value] }
            let contentKey = Self.hashKey(keyParts)
            let entryLock = try await lock(folder.appending(component: "lock"))
            defer { _ = try? entryLock.close() }
            let airDestination = folder.appending(component: contentKey).appendingPathExtension("air")
            let recordDestination = folder.appending(component: contentKey).appendingPathExtension("json")
            let stagedAir = folder.appending(component: "\(contentKey)-\(UUID().uuidString).air")
            let stagedRecord = folder.appending(component: "\(contentKey)-\(UUID().uuidString).json")
            _ = try? {
                defer {
                    _ = try? manager.removeItem(at: stagedAir)
                    _ = try? manager.removeItem(at: stagedRecord)
                }
                let encoded = try JSONEncoder().encode(SharedRecord(files: fileMap))
                try manager.copyItem(at: air, to: stagedAir)
                try encoded.write(to: stagedRecord, options: .atomic)
                _ = try? manager.removeItem(at: airDestination)
                try manager.moveItem(at: stagedAir, to: airDestination)
                _ = try? manager.removeItem(at: recordDestination)
                try manager.moveItem(at: stagedRecord, to: recordDestination)
                Self.evictShared(in: folder)
            }()
        }
    }

    private static func evictShared(in folder: URL) {
        let manager = FileManager.default
        let records = ((try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).filter { $0.pathExtension == "json" }
        let sorted = records.sorted { lhs, rhs in
            let leftDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rightDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return leftDate > rightDate
        }
        sorted.dropFirst(sharedVersionLimit).forEach { recordURL in
            _ = try? manager.removeItem(at: recordURL)
            _ = try? manager.removeItem(at: recordURL.deletingPathExtension().appendingPathExtension("air"))
        }
    }

    private static func tryClaimSlot(_ url: URL) -> FileDescriptor? {
        let descriptor = try? FileDescriptor.open(FilePath(url.path(percentEncoded: false)), .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite)
        return descriptor.flatMap { held in
            let locked = (try? held.tryLock(.exclusive)) == true
            let unused: FileDescriptor? = locked ? nil : held
            _ = try? unused?.close()
            return locked ? held : nil
        }
    }

    private func withSeat<Value>(in placesDirectory: URL, _ body: () async throws(CompilerError) -> Value) async throws(CompilerError) -> Value {
        let slot = try await acquireSeat(in: placesDirectory)
        defer { _ = try? slot.close() }
        return try await body()
    }

    private func acquireSeat(in placesDirectory: URL) async throws(CompilerError) -> FileDescriptor {
        let queueLock = try await lock(placesDirectory.appending(component: "line"))
        defer { _ = try? queueLock.close() }
        let slots = (0..<concurrency).map { index in placesDirectory.appending(component: "\(index)") }
        func claimSlot(_ remaining: ArraySlice<URL>) -> FileDescriptor? {
            switch remaining.first {
            case nil: nil
            case let slot?: Self.tryClaimSlot(slot) ?? claimSlot(remaining.dropFirst())
            }
        }
        func claim() async throws(CompilerError) -> FileDescriptor {
            switch claimSlot(slots[...]) {
            case let held?: return held
            case nil:
                try await Result { try await Task.sleep(for: .milliseconds(25)) }.mapError(CompilerError.underlying).get()
                return try await claim()
            }
        }
        return try await claim()
    }

    // --- [OPTIONS_AND_PATHS]

    private static func directoryPrefix(_ path: String) -> String { path.hasSuffix("/") ? path : path + "/" }

    private static func configPaths(in arguments: [String]) -> [String] {
        arguments.enumerated().compactMap { index, argument in index > 0 && arguments[index - 1] == "--config" ? argument : nil }
    }

    private static func nonSearchOptions(_ arguments: [String]) -> [String] {
        let separateSearch = Set(["-I", "-isystem", "-F"])
        return arguments.enumerated().compactMap { index, argument in
            let followsSeparate = index > 0 && separateSearch.contains(arguments[index - 1])
            let isSearch = followsSeparate || separateSearch.contains(argument) || argument.hasPrefix("-I") || argument.hasPrefix("-isystem") || argument.hasPrefix("-F")
            return isSearch ? nil : argument
        }
    }

    private static func airFolder(in store: URL, key: String) -> URL { store.appending(path: "air/\(key.prefix(2))/\(key)", directoryHint: .isDirectory) }

    private static func hashKey(_ parts: [String]) -> String {
        var hasher = SHA256()
        parts.forEach { part in
            hasher.update(data: Data(part.utf8))
            hasher.update(data: Data([0]))
        }
        return hex(Data(hasher.finalize()))
    }

    fileprivate static func hex(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: data.flatMap { byte in [digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]] }, as: UTF8.self)
    }

    private static func writeIfDifferent(_ data: Data, to url: URL) throws(CompilerError) {
        let current = try? Data(contentsOf: url, options: .mappedIfSafe)
        switch current == data {
        case true: ()
        case false: try CompilerError.catching { try data.write(to: url, options: .atomic) }
        }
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
            let absolute = URL(filePath: String(path), relativeTo: directory).absoluteURL.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
            return prefixes.contains(where: absolute.hasPrefix) ? nil : portablePath(absolute)
        }
        return Set(dependencies)
    }

    private func portablePath(_ path: String) -> String {
        let standardized = resolvedPath(path)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return standardized == rootPath ? "." : standardized.hasPrefix(prefix) ? String(standardized.dropFirst(prefix.count)) : standardized
    }

    private func resolvedPath(_ path: String) -> String { URL(filePath: path, relativeTo: directory).absoluteURL.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false) }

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
        do { return Data(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))) } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil } catch {
            throw .underlying(error)
        }
    }

    private func digest(_ url: URL) throws(CompilerError) -> Data { try CompilerError.catching { Data(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))) } }

    private func lock(_ file: URL) async throws(CompilerError) -> FileDescriptor {
        let descriptor = try CompilerError.catching { try FileDescriptor.open(FilePath(file.path(percentEncoded: false)), .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite) }
        do throws(Errno) {
            try await descriptor.lock(.exclusive)
            return descriptor
        } catch {
            _ = try? descriptor.close()
            throw .underlying(error)
        }
    }

    // --- [SUBPROCESSES]

    private func xcrun(_ arguments: [String], environment: Environment) async throws(CompilerError) -> String? {
        let result = try await Result { () async throws(any Error) in
            try await Subprocess.run(
                .name("xcrun"), arguments: Arguments(["--sdk", "macosx"] + arguments), environment: environment, workingDirectory: .init(rootPath),
                output: .string(limit: .max), error: .data(limit: .max))
        }.mapError(CompilerError.underlying).get()
        try CompilerError.catching { try FileHandle.standardError.write(contentsOf: result.standardError) }
        return result.terminationStatus.isSuccess ? result.standardOutput : nil
    }

    private func runMetal(_ resolved: ResolvedToolchain, arguments: [String], environment: Environment, suppressStderr: Bool = false) async throws(CompilerError) -> String? {
        let metalEnvironment = environment.updating(["SDKROOT": resolved.sdkPath])
        let result = try await Result { () async throws(any Error) in
            try await Subprocess.run(
                .path(FilePath(resolved.metal)), arguments: Arguments(arguments), environment: metalEnvironment, workingDirectory: .init(rootPath),
                output: .string(limit: .max), error: .data(limit: .max))
        }.mapError(CompilerError.underlying).get()
        try CompilerError.catching {
            let bytes = suppressStderr ? Data() : result.standardError
            try FileHandle.standardError.write(contentsOf: bytes)
        }
        return result.terminationStatus.isSuccess ? result.standardOutput : nil
    }
}
