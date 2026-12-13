internal import Concurrency
internal import CryptoKit
internal import Darwin
internal import Foundation
internal import Subprocess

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
    let options: [String]
    let configuration: [String]
    let sources: [String]
    let headers: [String]

    private var cache: URL { output.deletingLastPathComponent().appending(component: "Objects", directoryHint: .isDirectory) }

    private func file(_ id: UUID, in directory: URL) -> URL { directory.appending(component: id.uuidString).appendingPathExtension("air") }

    static func main() async {
        let parts = CommandLine.arguments.dropFirst().split(separator: "--", maxSplits: 3, omittingEmptySubsequences: false)
        do {
            switch (parts.count, parts.first?.first) {
            case (4, let output?) where !parts[2].isEmpty:
                let compiler = Self(output: URL(filePath: output), options: Array(parts[0].dropFirst()), configuration: Array(parts[1]), sources: Array(parts[2]), headers: Array(parts[3]))
                exit(try await compiler.build() ? EXIT_SUCCESS : EXIT_FAILURE)
            default: exit(EX_USAGE)
            }
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("error: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private func build() async throws -> Bool {
        let manager = FileManager.default
        try manager.createDirectory(at: cache, withIntermediateDirectories: true)
        let manifest = cache.appending(component: "Library.plist")
        let previous = try? PropertyListDecoder().decode(Library.self, from: Data(contentsOf: manifest))
        let declared = Set(configuration + sources + headers)
        let tracked = Set(previous?.objects.values.flatMap(\.headers) ?? [])
        let paths = declared.union(tracked.filter(manager.fileExists(atPath:)))
        let inputs = try fingerprints(paths)
        async let compiler = invoke(["metal", "--version"])
        async let sdk = invoke(["--show-sdk-build-version"])
        async let resources = invoke(["metal", "-print-resource-dir"])
        let driver = try digest(Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
        let tools = try await [compiler, sdk, resources]
        try FileHandle.standardError.write(contentsOf: Data(tools.map(\.diagnostics).joined().utf8))
        guard let version = tools[0].output, let build = tools[1].output, let root = tools[2].output?.trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty else { return false }
        let environment = ProcessInfo.processInfo.environment
        let search = ["CPATH", "CPLUS_INCLUDE_PATH", "SDKROOT", "DEVELOPER_DIR", "TOOLCHAINS"].map { environment[$0] ?? "" }
        let invocation = [version, build] + search + options + configuration
        let prior = previous?.inputs ?? [:]
        let changed = paths.union(prior.keys).filter { inputs[$0] != prior[$0] }
        let reusable = driver == previous?.driver && invocation == previous?.invocation && changed.isDisjoint(with: configuration) ? previous?.objects ?? [:] : [:]
        // A new header can shadow a previously resolved include. Recheck the edges before reusing AIR.
        let added = headers.contains { prior[$0] == nil }
        let candidates = sources.filter { reusable[$0] != nil && !changed.contains($0) }
        let unchanged: Set<String>
        switch (added, candidates.isEmpty) {
        case (true, false):
            let report = try await invoke(["metal"] + options + ["-M", "-MG", "-MP", "-MT", "shader"] + candidates)
            let entries = report.output?.split(separator: /(?m)^shader:/).map { Self.dependencies($0, excluding: root) } ?? []
            let matches = zip(candidates, entries).compactMap { source, headers in reusable[source]?.headers == headers ? source : nil }
            unchanged = entries.count == candidates.count ? Set(matches) : []
        default: unchanged = Set(candidates)
        }
        let pending = cache.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: pending, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: pending) }
        let objects = try await sources.concurrentMap { source -> (object: Library.Object?, diagnostics: String) in
            switch reusable[source] {
            case let object? where unchanged.contains(source) && changed.isDisjoint(with: object.headers) && FileManager.default.fileExists(atPath: file(object.id, in: cache).path(percentEncoded: false)):
                return (object, "")
            default:
                let id = UUID()
                let arguments = ["metal"] + options + ["-c", source, "-o", file(id, in: pending).path(percentEncoded: false), "-MD", "-MP", "-MT", "shader", "-MF", "-"]
                let result = try await invoke(arguments)
                return (result.output.map { Library.Object(id: id, headers: Self.dependencies($0[...], excluding: root)) }, result.diagnostics)
            }
        }
        try FileHandle.standardError.write(contentsOf: Data(objects.map(\.diagnostics).joined().utf8))
        let compiled = objects.compactMap(\.object)
        guard compiled.count == sources.count else { return false }
        let members = Dictionary(uniqueKeysWithValues: zip(sources, compiled))
        // Compiler-resolved paths may be outside the declared roots or have no header extension.
        let dependencies = Set(compiled.flatMap(\.headers)).union(declared)
        let captured = try fingerprints(dependencies, reusing: inputs)
        let signature: Data
        switch previous {
        case let state? where members == state.objects && (try? digest(output)) == state.output: signature = state.output
        default:
            let binaries = zip(sources, compiled).map { source, object in file(object.id, in: reusable[source]?.id == object.id ? cache : pending) }
            let target = pending.appending(component: output.lastPathComponent)
            let linked = try await invoke(["metal"] + options + binaries.map { $0.path(percentEncoded: false) } + ["-o", target.path(percentEncoded: false)])
            try FileHandle.standardError.write(contentsOf: Data(linked.diagnostics.utf8))
            guard linked.output != nil else { return false }
            let library = try Data(contentsOf: target, options: .mappedIfSafe)
            try binaries.filter { $0.deletingLastPathComponent() == pending }.forEach { try manager.moveItem(at: $0, to: cache.appending(component: $0.lastPathComponent)) }
            try library.write(to: output, options: .atomic)
            signature = Data(SHA256.hash(data: library))
        }
        let state = Library(driver: driver, invocation: invocation, inputs: captured, objects: members, output: signature)
        if state != previous { try PropertyListEncoder().encode(state).write(to: manifest, options: .atomic) }
        let used = Set(compiled.map { file($0.id, in: cache).lastPathComponent })
        try manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).filter { $0.pathExtension == "air" && !used.contains($0.lastPathComponent) }.forEach(manager.removeItem(at:))
        return true
    }

    private static func dependencies(_ report: Substring, excluding resources: String) -> Set<String> {
        // Each -MP target names one dependency without Make line wrapping.
        Set(report.split(separator: "\n\n").dropFirst().compactMap { rule -> String? in
            let path = rule.trimmingCharacters(in: .newlines).dropLast().replacing(/\\([ #\t])|\$\$/) { match in String(match.output.1 ?? "$") }
            guard !path.hasPrefix(resources + "/") else { return nil }
            return URL(filePath: String(path)).standardizedFileURL.path(percentEncoded: false)
        })
    }

    private func fingerprints(_ paths: Set<String>, reusing inputs: [String: Data] = [:]) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: paths.map { path in (path, try inputs[path] ?? digest(URL(filePath: path))) })
    }

    private func digest(_ url: URL) throws -> Data { try Data(SHA256.hash(data: Data(contentsOf: url, options: .mappedIfSafe))) }

    private func invoke(_ arguments: [String]) async throws -> (output: String?, diagnostics: String) {
        let result = try await Subprocess.run(.name("xcrun"), arguments: Arguments(["--sdk", "macosx"] + arguments), output: .string(limit: .max), error: .string(limit: .max))
        return (result.terminationStatus.isSuccess ? result.standardOutput : nil, result.standardError)
    }
}
