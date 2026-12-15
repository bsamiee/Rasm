internal import Foundation
internal import PackagePlugin

// --- [COMPOSITION] ---------------------------------------------------------------------

@main struct InterfaceDigestPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(NSError) -> [Command] {
        let native = target.dependencies.flatMap { dependency -> [any Target] in
            switch dependency {
            case .target(let target): [target]
            case .product(let product): product.targets
            @unknown default: []
            }
        }.compactMap { $0 as? SystemLibraryTarget }
        let script = context.package.directoryURL.appending(path: ".config/cmake/digest.cmake")
        do {
            return try native.compactMap { library in
                let files = try FileManager.default.contentsOfDirectory(at: library.directoryURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]).filter { file in
                    try file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                }
                let headers = files.filter { $0.pathExtension == "h" }.sorted { lhs, rhs in lhs.filePath < rhs.filePath }
                let compiled = files.contains { ["c", "cc", "cpp", "cxx", "m", "mm"].contains($0.pathExtension) }
                let manifest = compiled && !headers.isEmpty ? files.first { $0.lastPathComponent == "CMakeLists.txt" } : nil
                let declaration = try manifest.flatMap { try String(contentsOf: $0, encoding: .utf8).firstMatch(of: /\bFILE_SET\s+HEADERS\s+(?:TYPE\s+HEADERS\s+)?BASE_DIRS\s+"?([^"\s)]+)/) }
                switch (manifest, declaration) {
                case (let file?, let match?):
                    let root = URL(filePath: String(match.output.1), directoryHint: .isDirectory, relativeTo: file.deletingLastPathComponent()).absoluteURL
                    let output = context.pluginWorkDirectoryURL.appending(component: "\(library.name)Interface.swift")
                    return .buildCommand(
                        displayName: "Generate \(library.name) interface digest", executable: URL(filePath: "/usr/bin/env"),
                        arguments: [
                            "cmake", "-Dinterface_root:PATH=\(root.filePath)", "-Dinterface_headers:STRING=\(headers.map(\.filePath).joined(separator: ";"))",
                            "-Dinterface_output:FILEPATH=\(output.filePath)",
                            "-Dinterface_content:STRING=let \(library.name.prefix(1).lowercased())\(library.name.dropFirst())InterfaceDigest: UInt64 = 0x@digest@", "-P", script.filePath
                        ], inputFiles: headers + [script, file], outputFiles: [output])
                case (nil, _), (_, nil): return nil
                }
            }
        } catch { throw error as NSError }
    }
}

// --- [PROPERTIES] ----------------------------------------------------------------------

extension URL { fileprivate var filePath: String { path(percentEncoded: false) } }
