internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    fileprivate var filePath: String { path(percentEncoded: false) }

    fileprivate var headers: [URL] {
        get throws {
            try FileManager.default.subpathsOfDirectory(atPath: filePath).filter { path in path.hasSuffix(".h") && !path.split(separator: "/").contains { $0.hasPrefix(".") } }.map { name in
                appending(path: name)
            }
        }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main struct InterfaceDigestPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws -> [Command] {
        let native = target.dependencies.flatMap { dependency -> [any Target] in
            switch dependency {
            case .target(let target): [target]
            case .product(let product): product.targets
            @unknown default: []
            }
        }.compactMap { $0 as? SystemLibraryTarget }
        let tools = URL(filePath: #filePath, directoryHint: .notDirectory).appending(path: "../../../../..", directoryHint: .isDirectory).resolvingSymlinksInPath().standardizedFileURL
        let script = tools.appending(path: ".config/cmake/digest.cmake")
        let root = tools.appending(path: "libs/cpp", directoryHint: .isDirectory)
        let byPath = KeyPathComparator(\URL.filePath, comparator: String.StandardComparator.lexical)
        return try native.compactMap { library in
            let files = try FileManager.default.contentsOfDirectory(at: library.directoryURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]).filter { file in
                try file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            }
            let compiled = files.contains { ["c", "cc", "cpp", "cxx", "m", "mm"].contains($0.pathExtension) }
            let headers = try compiled ? library.directoryURL.headers.sorted(using: byPath) : []
            switch files.first(where: { $0.lastPathComponent == "CMakeLists.txt" }) {
            case let file? where !headers.isEmpty:
                let map = library.directoryURL.appending(component: "module.modulemap")
                let words = try String(contentsOf: map, encoding: .utf8).split(whereSeparator: \.isWhitespace)
                let imports = Set(zip(words, words.dropFirst()).compactMap { keyword, name in keyword == "use" ? String(name) : nil })
                let dependencies = target.recursiveTargetDependencies.filter { imports.contains($0.name) }
                let roots = Set(
                    (dependencies + dependencies.flatMap(\.recursiveTargetDependencies)).compactMap { module -> URL? in
                        switch module {
                        case let clang as ClangSourceModuleTarget: clang.publicHeadersDirectoryURL ?? clang.directoryURL
                        case let system as SystemLibraryTarget: system.directoryURL
                        default: nil
                        }
                    })
                let inputs = try roots.flatMap { try $0.headers }.sorted(using: byPath)
                let output = context.pluginWorkDirectoryURL.appending(component: "\(library.name)Interface.swift")
                return .buildCommand(
                    displayName: "Generate \(library.name) interface digest", executable: URL(filePath: "/usr/bin/env"),
                    arguments: [
                        "cmake", "-Dinterface_root:PATH=\(root.filePath)", "-Dinterface_headers:STRING=\(headers.map(\.filePath).joined(separator: ";"))",
                        "-Dinterface_output:FILEPATH=\(output.filePath)", "-Dinterface_content:STRING=let interfaceDigestFor\(library.name): UInt64 = 0x@digest@", "-P", script.filePath
                    ], inputFiles: headers + inputs + [script, file, map], outputFiles: [output])
            default: return nil
            }
        }
    }
}
