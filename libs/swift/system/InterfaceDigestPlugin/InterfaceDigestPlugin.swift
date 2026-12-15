internal import Foundation
internal import PackagePlugin

// --- [ERRORS] --------------------------------------------------------------------------

enum DigestPluginError: Error, CustomStringConvertible {
    case file(URL, CocoaError)

    var description: String {
        switch self {
        case .file(let url, let error): "\(url.path(percentEncoded: false)): \(error.localizedDescription)"
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@main struct InterfaceDigestPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(DigestPluginError) -> [Command] {
        try target.dependencies.flatMap(\.targets).compactMap { $0 as? SystemLibraryTarget }.map { native throws(DigestPluginError) in try native.interfaceDigestCommand(context: context) }.compactMap(
            \.self)
    }
}

// --- [PROPERTIES] ----------------------------------------------------------------------

extension TargetDependency {
    fileprivate var targets: [any Target] {
        switch self {
        case .target(let target): [target]
        case .product(let product): product.targets
        @unknown default: []
        }
    }
}

extension SystemLibraryTarget {
    fileprivate func interfaceDigestCommand(context: PluginContext) throws(DigestPluginError) -> Command? {
        let files = try directoryURL.reading { try FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) }.filter {
            file in (try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        let headers = files.filter { $0.pathExtension == "h" }.sorted { lhs, rhs in lhs.filePath < rhs.filePath }
        let compiled = files.contains { ["c", "cc", "cpp", "cxx", "m", "mm"].contains($0.pathExtension) }
        let script = context.package.directoryURL.appending(path: ".config/cmake/digest.cmake")
        let output = context.pluginWorkDirectoryURL.appending(component: "\(name)Interface.swift")
        return switch try compiled && !headers.isEmpty ? cmakeBaseDirectory() : nil {
        case let root?:
            .buildCommand(
                displayName: "Generate \(name) interface digest", executable: URL(filePath: "/usr/bin/env"),
                arguments: [
                    "cmake", "-Dinterface_root:PATH=\(root.filePath)", "-Dinterface_headers:STRING=\(headers.map(\.filePath).joined(separator: ";"))", "-Dinterface_output:FILEPATH=\(output.filePath)",
                    "-Dinterface_content:STRING=let \(name.prefix(1).lowercased())\(name.dropFirst())InterfaceDigest: UInt64 = 0x@digest@", "-P", script.filePath
                ], inputFiles: headers + [script, directoryURL.appending(component: "CMakeLists.txt")], outputFiles: [output])
        case nil: nil
        }
    }

    private func cmakeBaseDirectory() throws(DigestPluginError) -> URL? {
        let manifest = directoryURL.appending(component: "CMakeLists.txt")
        let base = URL(filePath: directoryURL.filePath, directoryHint: .isDirectory)
        return switch FileManager.default.fileExists(atPath: manifest.filePath) {
        case false: nil
        case true:
            try manifest.reading { try String(contentsOf: manifest, encoding: .utf8) }.matches(of: /\bBASE_DIRS\s+([^\s)]+)/).lazy.map { match in
                URL(filePath: String(match.output.1).trimmingCharacters(in: CharacterSet(charactersIn: "\"")), directoryHint: .isDirectory, relativeTo: base).absoluteURL.standardizedFileURL
            }.first { directory in (try? directory.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }
    }
}

extension URL {
    fileprivate var filePath: String { path(percentEncoded: false) }

    fileprivate func reading<Value>(_ body: () throws(any Error) -> Value) throws(DigestPluginError) -> Value {
        do { return try body() } catch { throw .file(self, error as? CocoaError ?? CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: self, NSUnderlyingErrorKey: error])) }
    }
}
