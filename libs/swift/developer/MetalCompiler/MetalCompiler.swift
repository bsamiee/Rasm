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

extension MetalSetting {
    static func arguments(in environment: [String: String]) -> [String] { environment[name].flatMap(Self.init(rawValue:))?.arguments ?? [] }
}

private enum MathMode: String, MetalSetting {
    case relaxed = "RELAXED", safe = "SAFE", fast = "FAST"

    static let name = "MTL_MATH_MODE"
    var arguments: [String] { ["-fmetal-math-mode=\(rawValue.lowercased())"] }
}

private enum FunctionPrecision: String, MetalSetting {
    case precise = "PRECISE", fast = "FAST"

    static let name = "MTL_MATH_FP32_FUNCTIONS"
    var arguments: [String] { ["-fmetal-math-fp32-functions=\(rawValue.lowercased())"] }
}

private enum DebugInformation: String, MetalSetting {
    case lineTables = "YES", sources = "INCLUDE_SOURCE"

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
    case tool(SubprocessError)
    case manifest(EncodingError)

    var errorDescription: String? {
        switch self {
        case .file(let error): error.localizedDescription
        case .tool(let error): error.localizedDescription
        case .manifest(let error): error.localizedDescription
        }
    }

    static func classifying(_ error: any Error) -> Self {
        switch error {
        case let failure as CocoaError: .file(failure)
        case let failure as SubprocessError: .tool(failure)
        case let failure as EncodingError: .manifest(failure)
        default: .file(CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: error]))
        }
    }

    static func catching<Value>(_ body: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw classifying(error) }
    }

    static func catching<Value>(_ body: () async throws(any Error) -> Value) async throws(Self) -> Value {
        do { return try await body() } catch { throw classifying(error) }
    }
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

    private var cache: URL { output.deletingLastPathComponent().appending(component: "Objects", directoryHint: .isDirectory) }

    private func file(_ id: UUID, in directory: URL) -> URL { directory.appending(component: id.uuidString).appendingPathExtension("air") }

    static func main() async {
        let parts = CommandLine.arguments.dropFirst().split(separator: "--", maxSplits: 3, omittingEmptySubsequences: false)
        do {
            switch (parts.count, parts.first?.first, parts.first?.dropFirst().first) {
            case (4, let output?, let directory?) where !parts[2].isEmpty:
                let compiler = Self(
                    output: URL(filePath: output), directory: URL(filePath: directory, directoryHint: .isDirectory), options: Array(parts[0].dropFirst(2)), configuration: Array(parts[1]),
                    sources: Array(parts[2]), headers: Array(parts[3]))
                exit(try await compiler.build() ? EXIT_SUCCESS : EXIT_FAILURE)
            default: exit(EX_USAGE)
            }
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("error: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private func build() async throws(CompilerError) -> Bool {
        let manager = FileManager.default
        try CompilerError.catching { try manager.createDirectory(at: cache, withIntermediateDirectories: true) }
        let manifest = cache.appending(component: "Library.plist")
        let previous = try? PropertyListDecoder().decode(Library.self, from: Data(contentsOf: manifest))
        let declared = Set(configuration + sources + headers)
        let tracked = Set(previous?.objects.values.flatMap(\.headers) ?? [])
        let paths = declared.union(tracked.filter(manager.fileExists(atPath:)))
        let inputs = try fingerprints(paths)
        let driver = try digest(Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
        let tools = try await [["metal", "--version"], ["--show-sdk-build-version"], ["metal", "-print-resource-dir"]].concurrentMap { arguments async throws(CompilerError) in try await invoke(arguments) }
        try emit(tools.map(\.diagnostics).joined())
        let version: String
        let build: String
        let root: String
        switch (tools[0].output, tools[1].output, tools[2].output?.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case let (compilerVersion?, sdkBuild?, resourceRoot?) where !resourceRoot.isEmpty: (version, build, root) = (compilerVersion, sdkBuild, resourceRoot)
        default: return false
        }
        let environment = ProcessInfo.processInfo.environment
        let search = ["CPATH", "CPLUS_INCLUDE_PATH", "SDKROOT", "DEVELOPER_DIR", "TOOLCHAINS", "MACOSX_DEPLOYMENT_TARGET"].map { environment[$0] ?? "" }
        let settings: [any MetalSetting.Type] = [MathMode.self, FunctionPrecision.self, DebugInformation.self]
        let compile = options + settings.flatMap { $0.arguments(in: environment) }
        let invocation = [version, build, directory.path(percentEncoded: false)] + search + compile + configuration
        let prior = previous?.inputs ?? [:]
        let changed = paths.union(prior.keys).filter { inputs[$0] != prior[$0] }
        let reusable = driver == previous?.driver && invocation == previous?.invocation && changed.isDisjoint(with: configuration) ? previous?.objects ?? [:] : [:]
        let added = headers.contains { prior[$0] == nil }
        let candidates = sources.filter { reusable[$0] != nil && !changed.contains($0) }
        let unchanged: Set<String>
        switch (added, candidates.isEmpty) {
        case (true, false):
            let report = try await invoke(["metal"] + compile + ["-M", "-MG", "-MP", "-MT", "shader"] + candidates)
            let entries = report.output?.split(separator: /(?m)^shader:/).map { dependencies($0, excluding: root) } ?? []
            let matches = zip(candidates, entries).compactMap { source, headers in reusable[source]?.headers == headers ? source : nil }
            unchanged = entries.count == candidates.count ? Set(matches) : []
        default: unchanged = Set(candidates)
        }
        let pending = cache.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try CompilerError.catching { try manager.createDirectory(at: pending, withIntermediateDirectories: false) }
        defer { try? manager.removeItem(at: pending) }
        let objects = try await sources.concurrentMap { source async throws(CompilerError) -> (object: Library.Object?, diagnostics: String) in
            switch reusable[source] {
            case let object?
            where unchanged.contains(source) && changed.isDisjoint(with: object.headers) && FileManager.default.fileExists(atPath: file(object.id, in: cache).path(percentEncoded: false)):
                return (object, "")
            default:
                let id = UUID()
                let arguments = ["metal"] + compile + ["-c", source, "-o", file(id, in: pending).path(percentEncoded: false), "-MD", "-MP", "-MT", "shader", "-MF", "-"]
                let result = try await invoke(arguments)
                return (result.output.map { Library.Object(id: id, headers: dependencies($0[...], excluding: root)) }, result.diagnostics)
            }
        }
        try emit(objects.map(\.diagnostics).joined())
        let compiled = objects.compactMap(\.object)
        switch compiled.count {
        case sources.count: break
        default: return false
        }
        let members = Dictionary(uniqueKeysWithValues: zip(sources, compiled))
        let dependenciesToHash = Set(compiled.flatMap(\.headers)).union(declared)
        let captured = try fingerprints(dependenciesToHash, reusing: inputs)
        let signature: Data
        switch previous {
        case let state? where members == state.objects && (try? digest(output)) == state.output: signature = state.output
        default:
            let binaries = zip(sources, compiled).map { source, object in file(object.id, in: reusable[source]?.id == object.id ? cache : pending) }
            let target = pending.appending(component: output.lastPathComponent)
            let linked = try await invoke(["metal"] + options + binaries.map { $0.path(percentEncoded: false) } + ["-o", target.path(percentEncoded: false)])
            try emit(linked.diagnostics)
            switch linked.output {
            case nil: return false
            case .some: break
            }
            signature = try CompilerError.catching {
                let library = try Data(contentsOf: target, options: .mappedIfSafe)
                try binaries.filter { $0.deletingLastPathComponent() == pending }.forEach { try manager.moveItem(at: $0, to: cache.appending(component: $0.lastPathComponent)) }
                try library.write(to: output, options: .atomic)
                return Data(SHA256.hash(data: library))
            }
        }
        let state = Library(driver: driver, invocation: invocation, inputs: captured, objects: members, output: signature)
        switch previous {
        case state: break
        default: try CompilerError.catching { try PropertyListEncoder().encode(state).write(to: manifest, options: .atomic) }
        }
        let used = Set(compiled.map { file($0.id, in: cache).lastPathComponent })
        try CompilerError.catching { try manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).filter { $0.pathExtension == "air" && !used.contains($0.lastPathComponent) }.forEach(manager.removeItem(at:)) }
        return true
    }

    private func dependencies(_ report: Substring, excluding resources: String) -> Set<String> {
        Set(
            report.split(separator: "\n\n").dropFirst().compactMap { rule -> String? in
                let path = rule.trimmingCharacters(in: .newlines).dropLast().replacing(/\\([ #\t])|\$\$/) { match in String(match.output.1 ?? "$") }
                return path.hasPrefix(resources + "/") ? nil : URL(filePath: String(path), relativeTo: directory).absoluteURL.standardizedFileURL.path(percentEncoded: false)
            })
    }

    private func fingerprints(_ paths: Set<String>, reusing inputs: [String: Data] = [:]) throws(CompilerError) -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: paths.map { path throws(CompilerError) in (path, try inputs[path] ?? digest(URL(filePath: path))) })
    }

    private func digest(_ url: URL) throws(CompilerError) -> Data { try CompilerError.catching { Data(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))) } }

    private func emit(_ diagnostics: String) throws(CompilerError) { try CompilerError.catching { try FileHandle.standardError.write(contentsOf: Data(diagnostics.utf8)) } }

    private func invoke(_ arguments: [String]) async throws(CompilerError) -> (output: String?, diagnostics: String) {
        let result = try await CompilerError.catching {
            try await Subprocess.run(
                .name("xcrun"), arguments: Arguments(["--sdk", "macosx"] + arguments), workingDirectory: .init(directory.path(percentEncoded: false)), output: .string(limit: .max),
                error: .string(limit: .max))
        }
        return (result.terminationStatus.isSuccess ? result.standardOutput : nil, result.standardError)
    }
}
