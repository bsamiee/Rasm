internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CMake {
    fileprivate func interface(in files: [URL], excluding contents: String) throws(any Error) -> [URL] {
        let excluded = Set(
            contents.split(whereSeparator: \.isNewline).compactMap { line in line.wholeMatch(of: #/ *exclude header "(.+)"/#).map { match in directory.appending(path: String(match.1)).filePath } })
        let headers = files.filter { $0.pathExtension == "h" && !excluded.contains($0.filePath) }.ordered
        let declared = Set(arguments(for: "target_interface").compactMap(\.first))
        let loops = arguments(for: "foreach").filter { $0.dropFirst().starts(with: ["IN", "LISTS"]) && declared.contains("${\($0[0])}") }
        let names = Set(loops.flatMap { $0.dropFirst(3) })
        let appended = arguments(for: "list").filter { $0.first == "APPEND" }.map { $0.dropFirst() }
        let definitions = arguments(for: "set").map { $0[...] } + appended
        let exposed = declared.union(definitions.filter { $0.first.map(names.contains) == true }.flatMap { $0.dropFirst() })
        let targets = arguments(for: "add_library").filter { !$0.contains("IMPORTED") }
        let libraries = targets.filter { $0.dropFirst().first == "SHARED" }.compactMap(\.first)
        let local = Set(targets.compactMap(\.first)).subtracting(libraries)
        let links = Dictionary(grouping: arguments(for: "target_link_libraries"), by: \.first)
        func exported(by member: String) -> [String] {
            links[member, default: []].flatMap { call -> [String] in
                let dependencies = call.dropFirst()
                let groups = dependencies.clauses(["PUBLIC", "INTERFACE", "PRIVATE"])
                return groups.isEmpty ? Array(dependencies) : groups.filter { $0.first != "PRIVATE" }.flatMap { $0.dropFirst() }
            }
        }
        func owned(_ name: String) throws(any Error) -> [URL] { try (exposed.contains(name) ? headers : []) + paths(for: name).filter { $0.pathExtension == "h" } }
        let sets = try libraries.flatMap { library -> [URL] in
            let components = arguments(for: "target_components").filter { $0.first == library }.flatMap { $0.dropFirst() }
            let queue = sequence(first: (members: components, visited: Set<String>())) { level in
                let visited = level.visited.union(level.members)
                let next = level.members.flatMap(exported).filter { name in local.contains(name) && !visited.contains(name) && !name.hasPrefix("-") && !name.contains(where: { "$/".contains($0) }) }
                    .distinct(by: \.self)
                return next.isEmpty ? nil : (next, visited)
            }
            return try owned(library) + queue.flatMap(\.members).flatMap(owned)
        }
        return sets.distinct { Data($0.filePath.utf8) }
    }
}

extension NativeModules {
    fileprivate func commands(for client: SwiftSourceModuleTarget, in folder: URL) throws(any Error) -> [Command] {
        let requested = client.selections("INTERFACE_DIGEST_")
        let native = root.resolvingSymlinksInPath()
        let candidates = client.native.filter { !requested.isEmpty || $0 is SystemLibraryTarget && $0.directoryURL.resolvingSymlinksInPath().lies(in: native) }
        let targets = Dictionary(grouping: candidates, by: \.name)
        let names = requested.isEmpty ? Array(targets.keys) : requested
        let commands = try names.sorted().compactMap { name -> Command? in
            let matches = targets[name, default: []]
            let target: any Target =
                switch matches.count {
                case 1 where !name.isEmpty: matches[0]
                default: throw PluginError.selection(client.name, name, matches.map(\.directoryURL))
                }
            let directory = target.directoryURL
            let manifest = directory.appending(component: "CMakeLists.txt")
            let headers = (target as? ClangSourceModuleTarget)?.publicHeadersDirectoryURL ?? directory
            let processor = directory.appending(component: "processor")
            let eligible = try directory.resolvingSymlinksInPath().lies(in: native) && manifest.isFile && headers.appending(component: "module.modulemap").isFile
            let files = try eligible ? self.files(in: directory) : []
            let unit = files.contains { ["c", "cc", "cpp", "cxx", "m", "mm"].contains($0.pathExtension) && !$0.lies(in: processor) }
            let package = try unit && files.contains { $0.pathExtension == "h" } ? self.manifest(at: manifest) : nil
            let local = directory.appending(component: "module.modulemap")
            let seeds = try package?.interface(in: files, excluding: local.isFile ? contents(of: local) : "") ?? []
            let image: String
            switch package?.project {
            case let project? where !seeds.isEmpty: image = project
            case _ where requested.isEmpty: return nil
            default: throw PluginError.declaration(manifest, "shared library interface for \(name)")
            }
            let modules = try reachable(from: module(target))
            let roots = modules.flatMap { [$0.directory, $0.headers] }.distinct(by: \.filePath)
            let sources = try roots.flatMap { root in root == target.directoryURL ? files : try self.files(in: root) }.filter { file in
                file.isHeader || ["CMakeLists.txt", "module.modulemap"].contains(file.lastPathComponent)
            }
            let reached = try includes(from: seeds, in: [native])
            let inputs = sources + maps(for: modules) + seeds + reached + [checkout.appending(path: ".config/cmake/package.cmake")]
            let content = "let interfaceDigestFor\(name): UInt64 = 0x@digest@\\nlet libraryNameFor\(name) = \"\(image)\""
            let output = folder.appending(component: "\(name)Interface.swift")
            return try InterfaceDigest(self, root: native, headers: seeds, reading: inputs).command(name, writing: content, to: output)
        }
        try Task.checkCancellation()
        return commands
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct InterfaceDigestPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(any Error) -> [Command] {
        try (target as? SwiftSourceModuleTarget).map { client in try NativeModules(context.package, for: client).commands(for: client, in: context.pluginWorkDirectoryURL) } ?? []
    }
}
