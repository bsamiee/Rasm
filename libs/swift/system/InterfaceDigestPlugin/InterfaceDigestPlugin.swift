internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL { fileprivate var filePath: String { path(percentEncoded: false) } }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
        let root = context.package.directoryURL.appending(path: "libs/cpp", directoryHint: .isDirectory)
        let tree = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let declared = (tree?.compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "h" }.sorted { lhs, rhs in lhs.filePath < rhs.filePath }
        do {
            return try native.compactMap { library in
                let files = try FileManager.default.contentsOfDirectory(at: library.directoryURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]).filter { file in
                    try file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                }
                let headers = declared.filter { $0.filePath.hasPrefix(library.directoryURL.appending(path: "", directoryHint: .isDirectory).filePath) }
                let compiled = files.contains { ["c", "cc", "cpp", "cxx", "m", "mm"].contains($0.pathExtension) }
                let manifest = compiled && !headers.isEmpty ? files.first { $0.lastPathComponent == "CMakeLists.txt" } : nil
                switch manifest {
                case let file?:
                    let output = context.pluginWorkDirectoryURL.appending(component: "\(library.name)Interface.swift")
                    return .buildCommand(
                        displayName: "Generate \(library.name) interface digest", executable: URL(filePath: "/usr/bin/env"),
                        arguments: [
                            "cmake", "-Dinterface_root:PATH=\(root.filePath)", "-Dinterface_headers:STRING=\(headers.map(\.filePath).joined(separator: ";"))",
                            "-Dinterface_output:FILEPATH=\(output.filePath)",
                            "-Dinterface_content:STRING=let \(library.name.prefix(1).lowercased())\(library.name.dropFirst())InterfaceDigest: UInt64 = 0x@digest@", "-P", script.filePath
                        ], inputFiles: declared + [script, file], outputFiles: [output])
                case nil: return nil
                }
            }
        } catch { throw error as NSError }
    }
}
