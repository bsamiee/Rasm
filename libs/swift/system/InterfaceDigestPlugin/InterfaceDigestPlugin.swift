internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NativeModules {
    fileprivate func commands(for client: SwiftSourceModuleTarget, in folder: URL) throws(any Error) -> [Command] {
        let requested = client.selections("INTERFACE_DIGEST_")
        let automatic = requested.isEmpty
        let native = destination(root)
        let direct = client.native
        let candidates = Dictionary(grouping: direct.filter { (automatic ? $0 is SystemLibraryTarget : requested.contains($0.name)) && destination($0.directoryURL).lies(in: native) }, by: \.name)
        let names = automatic ? Array(candidates.keys) : requested
        let claims = try names.sorted().compactMap { name -> (target: any Target, project: String, headers: [URL])? in
            let matches = candidates[name, default: []]
            let target: any Target =
                switch matches.count {
                case 1 where !name.isEmpty: matches[0]
                default: throw PluginError.selection(client.name, name, (matches.isEmpty ? direct : matches).map(\.directoryURL).ordered)
                }
            let directory = target.directoryURL
            let manifest = directory.appending(component: "CMakeLists.txt")
            let headers = (target as? ClangSourceModuleTarget)?.publicHeadersDirectoryURL ?? directory
            let map = headers.appending(component: "module.modulemap")
            let imported = try map.isFile
            let build = try imported ? self.manifest(at: manifest) : nil
            let files = try build?.project == nil ? [] : self.files(in: directory)
            let processor = directory.appending(component: "processor")
            let unit = files.contains { ["c", "cc", "cpp", "cxx", "m", "mm"].contains($0.pathExtension) && !$0.lies(in: processor) }
            let missing = [
                (map, "import map", imported), (manifest, "build manifest", build != nil), (manifest, "project", build?.project != nil), (directory, "native sources", unit),
                (directory, "C headers", files.contains { $0.pathExtension == "h" })
            ].first { !$0.2 }
            let local = directory.appending(component: map.lastPathComponent)
            let seeds = try missing == nil ? build?.interface(in: files, excluding: local == map || local.isFile ? contents(of: local) : "") ?? [] : []
            return switch build?.project {
            case let project? where !seeds.isEmpty: (target, project, seeds)
            case _ where automatic: nil
            default: throw PluginError.declaration(missing?.0 ?? manifest, "\(missing?.1 ?? "shared library interface") for \(name)")
            }
        }
        try Task.checkCancellation()
        let sensitive =
            try claims.count < 2 || (folder.parents.first { try $0.kind == .directory }?.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames ?? true)
        let owners = Dictionary(grouping: claims.map(\.target)) { sensitive ? $0.name : $0.name.folding(options: .caseInsensitive, locale: nil) }
        let conflict = owners.lazy.filter { $0.value.count > 1 }.min { first, second in first.key < second.key }?.value
        return switch conflict {
        case let group?: throw PluginError.selection(client.name, group.map(\.name).joined(separator: ", "), group.map(\.directoryURL))
        case nil:
            try claims.map { target, project, headers in
                let name = target.name
                let modules = try reachable(from: module(target))
                let roots = modules.flatMap { [$0.directory, $0.headers] }.distinct { Array($0.filePath.utf8) }
                let sources = try roots.flatMap { try files(in: $0) }.filter { $0.isHeader || $0.lastPathComponent == "CMakeLists.txt" || $0.lastPathComponent == "module.modulemap" }
                let reached = try includes(from: headers, in: [native])
                let inputs = sources + maps(for: modules) + headers + reached + [checkout.appending(path: ".config/cmake/package.cmake")]
                let library = project.unicodeScalars.map { scalar in
                    switch scalar {
                    case "@", ";", "\\", "\n": "\\u{\(String(scalar.value, radix: 16))}"
                    default: scalar.escaped(asASCII: false)
                    }
                }.joined()
                let content = "nonisolated let `interfaceDigestFor\(name)`: UInt64 = 0x@digest@\\nnonisolated let `libraryNameFor\(name)` = \"\(library)\""
                let output = folder.appending(component: "\(name)Interface.swift")
                return try InterfaceDigest(self, root: native, headers: headers, reading: inputs).command(name, writing: content, to: output)
            }
        }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct InterfaceDigestPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(any Error) -> [Command] {
        try (target as? SwiftSourceModuleTarget).map { client in try NativeModules(context.package, for: client).commands(for: client, in: context.pluginWorkDirectoryURL) } ?? []
    }
}
