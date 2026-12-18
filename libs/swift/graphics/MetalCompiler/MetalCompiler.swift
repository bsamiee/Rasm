internal import Concurrency
internal import CryptoKit
internal import Darwin
internal import Foundation
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

private protocol MetalSetting: RawRepresentable<String> {
    static var name: String { get }
    var arguments: [String] { get }
}

extension MetalSetting { static func arguments(in environment: [String: String]) -> [String] { environment[name].flatMap(Self.init(rawValue:))?.arguments ?? [] } }

private enum MathMode: String, MetalSetting {
    case relaxed = "RELAXED"
    case safe = "SAFE"
    case fast = "FAST"

    static let name = "MTL_MATH_MODE"
    var arguments: [String] { ["-fmetal-math-mode=\(rawValue.lowercased())"] }
}

private enum FunctionPrecision: String, MetalSetting {
    case precise = "PRECISE"
    case fast = "FAST"

    static let name = "MTL_MATH_FP32_FUNCTIONS"
    var arguments: [String] { ["-fmetal-math-fp32-functions=\(rawValue.lowercased())"] }
}

private enum DebugInformation: String, MetalSetting {
    case lineTables = "YES"
    case sources = "INCLUDE_SOURCE"

    static let name = "MTL_ENABLE_DEBUG_INFO"

    var arguments: [String] {
        switch self {
        case .lineTables: ["-gline-tables-only"]
        case .sources: ["-gline-tables-only", "-frecord-sources"]
        }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

private enum CompilerError: LocalizedError {
    case file(CocoaError)
    case system(Errno)
    case tool(SubprocessError)
    case manifest(EncodingError)
    case modifiedInputs([String])

    var errorDescription: String? {
        switch self {
        case .file(let error): error.localizedDescription
        case .system(let error): error.description
        case .tool(let error): error.localizedDescription
        case .manifest(let error): error.localizedDescription
        case .modifiedInputs(let paths): "Metal inputs changed during compilation: \(paths.joined(separator: ", "))"
        }
    }

    static func classifying(_ error: any Error) -> Self {
        switch error {
        case let failure as CocoaError: .file(failure)
        case let failure as Errno: .system(failure)
        case let failure as SubprocessError: .tool(failure)
        case let failure as EncodingError: .manifest(failure)
        default: .file(CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: error]))
        }
    }

    static func catching<Value>(_ body: () throws(any Error) -> Value) throws(Self) -> Value { do { return try body() } catch { throw classifying(error) } }
}

// --- [MODELS] --------------------------------------------------------------------------

private struct Library: Codable, Equatable, Sendable {
    struct Object: Codable, Equatable, Sendable {
        let id: UUID
        let headers: Set<String>
    }

    let driver: Data
    let invocation: [String]
    let inputs: [String: Data]
    let headers: Set<String>
    let objects: [String: Object]
    let output: Data
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@main private struct MetalCompiler: Sendable {
    let output: URL
    let directory: URL
    let options: [String]
    let configuration: [String]
    let sources: [String]
    let headers: [String]

    private static let developerDirectory = ProcessInfo.processInfo.environment["DEVELOPER_DIR"].flatMap { directory in URL(filePath: directory).pathExtension == "xctoolchain" ? nil : directory }

    private var cache: URL { output.deletingLastPathComponent().appending(component: "Objects", directoryHint: .isDirectory) }

    private func file(_ id: UUID, in directory: URL) -> URL { directory.appending(component: id.uuidString).appendingPathExtension("air") }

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
        let lockFile = cache.appending(component: "Library.lock").path(percentEncoded: false)
        let lock = try CompilerError.catching { try FileDescriptor.open(FilePath(lockFile), .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite) }
        defer { _ = try? lock.close() }
        while flock(lock.rawValue, LOCK_EX) != 0 {
            let failure = Errno(rawValue: errno)
            switch failure {
            case .interrupted: continue
            default: throw .system(failure)
            }
        }
        let manifest = cache.appending(component: "Library.plist")
        let previous: Library? =
            switch manager.fileExists(atPath: manifest.path(percentEncoded: false)) {
            case false: nil
            case true:
                switch Result(catching: { try PropertyListDecoder().decode(Library.self, from: Data(contentsOf: manifest)) }) {
                case .success(let decoded): decoded
                case .failure: nil
                }
            }
        let declared = Set(configuration + sources)
        let tracked = Set(sources.flatMap { previous?.objects[$0]?.headers ?? [] })
        let paths = declared.union(tracked.filter(manager.fileExists(atPath:)))
        let inputs = try fingerprints(paths)
        let driver = try digest(Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
        let tools = try await [["metal", "--version"], ["--show-sdk-build-version"], ["metal", "-print-resource-dir"]].concurrentMap { arguments async throws(CompilerError) in
            try await invoke(arguments)
        }
        try emit(tools.map(\.diagnostics).joined())
        return switch (tools[0].output, tools[1].output, tools[2].output?.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case (let version?, let build?, let root?) where !root.isEmpty:
            try await compileAndLink(
                manager: manager, manifest: manifest, previous: previous, declared: declared, paths: paths, inputs: inputs, driver: driver, version: version, build: build, root: root)
        default: false
        }
    }

    private func compileAndLink(
        manager: FileManager, manifest: URL, previous: Library?, declared: Set<String>, paths: Set<String>, inputs: [String: Data], driver: Data, version: String, build: String, root: String
    ) async throws(CompilerError) -> Bool {
        let environment = ProcessInfo.processInfo.environment
        let search = ["CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "MACOSX_DEPLOYMENT_TARGET"].map { environment[$0] ?? "" } + [Self.developerDirectory ?? ""]
        let settings: [any MetalSetting.Type] = [MathMode.self, FunctionPrecision.self, DebugInformation.self]
        let compile = options + settings.flatMap { $0.arguments(in: environment) }
        let invocation = [version, build, root, directory.path(percentEncoded: false)] + search + compile + configuration
        let prior = previous?.inputs ?? [:]
        let changed = paths.union(prior.keys).filter { inputs[$0] != prior[$0] }
        let reusable = driver == previous?.driver && invocation == previous?.invocation && changed.isDisjoint(with: configuration) ? previous?.objects ?? [:] : [:]
        let declaredHeaders = Set(headers)
        let added = !declaredHeaders.isSubset(of: previous?.headers ?? [])
        let candidates = sources.filter { reusable[$0] != nil && !changed.contains($0) }
        let unchanged: Set<String> =
            switch (added, candidates.isEmpty) {
            case (true, false):
                try await { () async throws(CompilerError) in
                    let report = try await invoke(["metal"] + compile + ["-M", "-MG", "-MP", "-MT", "shader"] + candidates)
                    let entries = report.output?.split(separator: /(?m)^shader:/).map { dependencies($0, excluding: root) } ?? []
                    let matches = zip(candidates, entries).compactMap { source, headers in reusable[source]?.headers == headers ? source : nil }
                    return entries.count == candidates.count ? Set(matches) : []
                }()
            default: Set(candidates)
            }
        let pending = cache.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try CompilerError.catching { try manager.createDirectory(at: pending, withIntermediateDirectories: false) }
        defer { _ = Result { try manager.removeItem(at: pending) } }
        let objects = try await sources.concurrentMap { source async throws(CompilerError) -> (object: Library.Object?, diagnostics: String) in
            switch reusable[source] {
            case let object?
            where unchanged.contains(source) && changed.isDisjoint(with: object.headers) && FileManager.default.fileExists(atPath: file(object.id, in: cache).path(percentEncoded: false)): (object, "")
            default:
                try await { () async throws(CompilerError) in
                    let id = UUID()
                    let arguments = ["metal"] + compile + ["-c", source, "-o", file(id, in: pending).path(percentEncoded: false), "-MD", "-MP", "-MT", "shader", "-MF", "-"]
                    let result = try await invoke(arguments)
                    return (result.output.map { Library.Object(id: id, headers: dependencies($0[...], excluding: root)) }, result.diagnostics)
                }()
            }
        }
        try emit(objects.map(\.diagnostics).joined())
        let compiled = objects.compactMap(\.object)
        return switch compiled.count == sources.count {
        case false: false
        case true:
            try await finalize(
                manager: manager, manifest: manifest, pending: pending, previous: previous, declared: declared, headers: declaredHeaders, inputs: inputs, driver: driver, invocation: invocation,
                reusable: reusable, compiled: compiled)
        }
    }

    private func finalize(
        manager: FileManager, manifest: URL, pending: URL, previous: Library?, declared: Set<String>, headers: Set<String>, inputs: [String: Data], driver: Data, invocation: [String],
        reusable: [String: Library.Object], compiled: [Library.Object]
    ) async throws(CompilerError) -> Bool {
        let members = Dictionary(uniqueKeysWithValues: zip(sources, compiled))
        let dependenciesToHash = Set(compiled.flatMap(\.headers)).union(declared)
        let captured = previous?.objects == members ? inputs.filter { dependenciesToHash.contains($0.key) } : try fingerprints(dependenciesToHash)
        let changed = dependenciesToHash.filter { path in inputs[path].map { $0 != captured[path] } ?? false }
        switch changed.isEmpty {
        case false: throw .modifiedInputs(changed.sorted())
        case true: ()
        }
        let existingOutput = manager.fileExists(atPath: output.path(percentEncoded: false)) ? try digest(output) : nil
        let signature: Data? =
            switch previous {
            case let state? where members == state.objects && existingOutput == state.output: state.output
            default: try await linkLibrary(manager: manager, pending: pending, reusable: reusable, compiled: compiled)
            }
        return switch signature {
        case nil: false
        case let signature?:
            try { () throws(CompilerError) in
                let state = Library(driver: driver, invocation: invocation, inputs: captured, headers: headers, objects: members, output: signature)
                switch previous == state {
                case true: ()
                case false: try CompilerError.catching { try PropertyListEncoder().encode(state).write(to: manifest, options: .atomic) }
                }
                let used = Set(compiled.map { file($0.id, in: cache).lastPathComponent })
                try CompilerError.catching {
                    try manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).filter { $0.pathExtension == "air" && !used.contains($0.lastPathComponent) }.forEach(
                        manager.removeItem(at:))
                }
                return true
            }()
        }
    }

    private func linkLibrary(manager: FileManager, pending: URL, reusable: [String: Library.Object], compiled: [Library.Object]) async throws(CompilerError) -> Data? {
        let binaries = zip(sources, compiled).map { source, object in file(object.id, in: reusable[source]?.id == object.id ? cache : pending) }
        let target = pending.appending(component: output.lastPathComponent)
        let linked = try await invoke(["metal"] + options + binaries.map { $0.path(percentEncoded: false) } + ["-o", target.path(percentEncoded: false)])
        try emit(linked.diagnostics)
        return switch linked.output {
        case nil: nil
        case .some:
            try CompilerError.catching {
                let library = try Data(contentsOf: target, options: .mappedIfSafe)
                try binaries.filter { $0.deletingLastPathComponent() == pending }.forEach { try manager.moveItem(at: $0, to: cache.appending(component: $0.lastPathComponent)) }
                try library.write(to: output, options: .atomic)
                return Data(SHA256.hash(data: library))
            }
        }
    }

    private func dependencies(_ report: Substring, excluding resources: String) -> Set<String> {
        Set(
            report.split(separator: "\n\n").dropFirst().compactMap { rule -> String? in
                let path = rule.trimmingCharacters(in: .newlines).dropLast().replacing(/\\([ #\t])|\$\$/) { match in String(match.output.1 ?? "$") }
                return path.hasPrefix(resources + "/") ? nil : URL(filePath: String(path), relativeTo: directory).absoluteURL.standardizedFileURL.path(percentEncoded: false)
            })
    }

    private func fingerprints(_ paths: Set<String>) throws(CompilerError) -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: paths.map { path throws(CompilerError) in (path, try digest(URL(filePath: path))) })
    }

    private func digest(_ url: URL) throws(CompilerError) -> Data { try CompilerError.catching { Data(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))) } }

    private func emit(_ diagnostics: String) throws(CompilerError) { try CompilerError.catching { try FileHandle.standardError.write(contentsOf: Data(diagnostics.utf8)) } }

    private func invoke(_ arguments: [String]) async throws(CompilerError) -> (output: String?, diagnostics: String) {
        let result = try await Result { () async throws(any Error) in
            try await Subprocess.run(
                .name("xcrun"), arguments: Arguments(["--sdk", "macosx"] + arguments), environment: .inherit.updating(["SDKROOT": nil, "TOOLCHAINS": nil, "DEVELOPER_DIR": Self.developerDirectory]),
                workingDirectory: .init(directory.path(percentEncoded: false)), output: .string(limit: .max), error: .string(limit: .max))
        }.mapError(CompilerError.classifying).get()
        return (result.terminationStatus.isSuccess ? result.standardOutput : nil, result.standardError)
    }
}
