internal import Concurrency
internal import CryptoKit
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

private enum CompilerError: Error, CustomStringConvertible {
    case failed(String, TerminationStatus)
    case modified([String])

    var description: String {
        switch self {
        case .failed(let tool, let status): "\(tool) \(status)"
        case .modified(let files): "Inputs of \(files.joined(separator: ", ")) changed during compilation"
        }
    }
}

private struct Toolchain: Sendable {
    let environment: Environment
    let directory: FilePath

    @discardableResult func run(_ tool: String, _ arguments: [String]) async throws(any Error) -> String {
        let result = try await Subprocess.run(
            .name(tool), arguments: Arguments(arguments), environment: environment, workingDirectory: directory, output: .string(limit: .max), error: .currentStandardError)
        return switch result.terminationStatus {
        case .exited(0): result.standardOutput
        case let status: throw CompilerError.failed(tool, status)
        }
    }

    @discardableResult func metal(_ arguments: [String]) async throws(any Error) -> String { try await run("xcrun", ["--sdk", "macosx", "metal"] + arguments) }

    func product(of files: [String], with flags: [String], at location: () throws(any Error) -> URL) async throws(any Error) -> URL {
        let product = try location()
        switch try product.status() {
        case .some: return product
        case nil:
            let stage = product.deletingLastPathComponent().appending(component: UUID().uuidString)
            try await metal(flags + files + ["-o", stage.localPath.string])
            try CompilerError.require(location() == product, .modified(files))
            try stage.localPath.rename(to: product.localPath)
            return product
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func fingerprint(_ parts: [Data]) -> String { SHA256.hash(data: Data(parts.flatMap { part in SHA256.hash(data: part) })).hexEncodedString() }

private func prerequisites(in report: String) -> [[String]] {
    let rules: [Substring] = report.replacing("\\\n", with: "").split(separator: "\n")
    return rules.map { rule -> [String] in
        rule.matches(of: /(?:\\.|[^ \\])+/).dropFirst().map { word -> String in
            let path: Substring = word.output.replacing(/\\(.)/) { escape in escape.output.1 }
            return String(path.replacing("$$", with: "$"))
        }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalCompiler {
    static func main() async {
        do { try await build() } catch {
            _ = try? FileDescriptor.standardError.writeAll("error: \(error)\n".utf8)
            exit(EXIT_FAILURE)
        }
    }

    private static func build() async throws(any Error) {
        let groups = CommandLine.arguments.dropFirst().split(separator: "--").map { Array($0) }
        let (output, client, target, script) = (groups[0][0], groups[0][1], groups[0][2], groups[0][3])
        let (flags, units) = (groups[2].map { flag in flag.replacing(client, with: "./") }, groups[3].map { unit in unit.replacing(client, with: "./") })
        let settings = ProcessInfo.processInfo.environment
        let developer = settings["DEVELOPER_DIR"].flatMap { path in FilePath(path).extension == "xctoolchain" ? nil : path }
        let toolchain = Toolchain(environment: .inherit.updating(["TOOLCHAINS": nil, "DEVELOPER_DIR": developer]), directory: FilePath(client))

        // --- [CACHE]

        let level = settings["MTL_ENABLE_DEBUG_INFO"] ?? (settings["CONFIGURATION"] == "Debug" ? "INCLUDE_SOURCE" : "NO")
        let recording = level == "INCLUDE_SOURCE" ? ["-frecord-sources"] : []
        let compiling = flags + recording + (level == "NO" ? [] : ["-gline-tables-only"])
        let sdk = try await toolchain.run("xcrun", ["--sdk", "macosx", "--show-sdk-build-version"])
        let version = try await toolchain.metal(["--version"]).prefix { character in character != "\n" }
        let identity = [sdk, String(version), settings["MACOSX_DEPLOYMENT_TARGET"] ?? "", target] + compiling

        let store =
            settings["METAL_AIR_CACHE_DIR"]
            ?? String(unsafeUninitializedCapacity: Int(PATH_MAX)) { bytes in
                unsafe bytes.withMemoryRebound(to: CChar.self) { path in unsafe confstr(_CS_DARWIN_USER_CACHE_DIR, path.baseAddress, path.count) } - 1
            }

        let cache = URL(filePath: store, directoryHint: .isDirectory).appending(path: "metal-air/\(fingerprint(identity.map { part in Data(part.utf8) }))", directoryHint: .isDirectory)
        let (layout, lockfile) = (cache.appending(component: "layout.metal"), cache.appending(component: "lock"))
        try cache.createDirectory()
        let lock = try await OwnedFileDescriptor.openLocked(at: lockfile.localPath)
        let interface = try layout.localPath.string

        // --- [OBJECTS]

        try await toolchain.run("cmake", groups[1] + ["-Dinterface_output:STRING=\(interface)", "-Dinterface_content:STRING=[[visible]] void layout_@digest@() {}", "-P", script])
        let sources = units + [interface]
        let dependencies = try await prerequisites(in: toolchain.metal(flags + ["-MM"] + sources))

        let objects = try await Array(zip(sources, dependencies)).concurrentMap(maxConcurrent: 1) { source, files async throws(any Error) in
            try await toolchain.product(of: [source], with: compiling + ["-fdebug-prefix-map=\(client)=/^checkout/", "-c"]) { () throws(any Error) in
                let contents = try files.map { file throws(any Error) in try Data(contentsOf: URL(filePath: file, relativeTo: URL(filePath: client))) }
                return cache.appending(component: fingerprint([Data(source.utf8)] + contents)).appendingPathExtension("air")
            }
        }

        // --- [OUTPUT]

        let library = try await toolchain.product(of: objects.map { object in try object.localPath.string }, with: flags.prefix(2) + recording) {
            cache.appending(component: fingerprint(objects.map { object in Data(object.lastPathComponent.utf8) })).appendingPathExtension("metallib")
        }

        let kept = Set((objects + [library, layout, lockfile]).map(\.lastPathComponent))
        try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).filter { file in !kept.contains(file.lastPathComponent) }.forEach(FileManager.default.removeItem(at:))
        try await toolchain.run("cmake", ["-E", "copy_if_different", library.localPath.string, output])
        try lock.close()
    }
}
