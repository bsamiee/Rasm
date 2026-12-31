internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CMake {
    fileprivate func interface(in files: [URL], excluding contents: String) throws(any Error) -> [URL] {
        let excluded = Set(
            contents.split(whereSeparator: \.isNewline).compactMap { line in line.wholeMatch(of: #/ *exclude header "(.+)"/#).map { match in directory.appending(path: String(match.1)).filePath } })
        let headers = files.filter { $0.pathExtension == "h" && !excluded.contains($0.filePath) }.ordered
        let declared = calls.filter { $0.name == "target_interface" }.compactMap(\.arguments.first)
        let loops = calls.filter { $0.name == "foreach" && $0.arguments.dropFirst().starts(with: ["IN", "LISTS"]) }
        let members = loops.flatMap { loop -> [String] in
            let names = loop.arguments.dropFirst(3)
            let definitions = calls.flatMap { call -> ArraySlice<String> in
                let values: ArraySlice<String> =
                    switch call.name {
                    case "set": call.arguments[...]
                    case "list" where call.arguments.first == "APPEND": call.arguments.dropFirst()
                    default: []
                    }
                return values.first.map(names.contains) == true ? values.dropFirst() : []
            }
            return declared.contains("${\(loop.arguments[0])}") ? definitions : []
        }
        let exposed = Set(declared + members)
        let libraries = shared
        let local = Set(calls.filter { $0.name == "add_library" && !$0.arguments.contains("IMPORTED") }.compactMap(\.arguments.first)).subtracting(libraries)
        let links = calls.filter { $0.name == "target_link_libraries" }
        func exported(by member: String) -> [String] {
            links.filter { $0.arguments.first == member }.flatMap { call -> [String] in
                let dependencies = call.arguments.dropFirst()
                let groups = dependencies.clauses(["PUBLIC", "INTERFACE", "PRIVATE"])
                return groups.isEmpty ? Array(dependencies) : groups.filter { $0.first != "PRIVATE" }.flatMap { $0.dropFirst() }
            }
        }
        func owned(_ name: String) throws(any Error) -> [URL] {
            let extra = try paths(for: name).map { value -> URL in
                switch value.firstIndex(of: "$") {
                case nil: URL(filePath: value, directoryHint: .notDirectory, relativeTo: directory).absoluteURL
                case .some: throw PluginError.declaration(directory.appending(component: "CMakeLists.txt"), name)
                }
            }
            return (exposed.contains(name) ? headers : []) + extra.filter { $0.pathExtension == "h" }
        }
        let sets = try libraries.flatMap { library -> [URL] in
            let components = calls.filter { $0.name == "target_components" && $0.arguments.first == library }.flatMap { $0.arguments.dropFirst() }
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
        let direct = client.native
        let candidates =
            requested.isEmpty ? direct.filter { target in target is SystemLibraryTarget && target.directoryURL.resolvingSymlinksInPath().lies(in: root.resolvingSymlinksInPath()) } : direct
        let names = requested.isEmpty ? candidates.map(\.name) : requested
        let targets = Dictionary(grouping: candidates, by: \.name)
        let commands = try names.sorted().compactMap { name -> Command? in
            let matches = targets[name, default: []]
            let output = folder.appending(component: "\(name)Interface.swift")
            let command = try matches.count == 1 && !name.isEmpty ? self.command(for: matches[0], output: output) : nil
            return switch command {
            case let command?: command
            case nil where requested.isEmpty && matches.count == 1: nil
            case nil: throw PluginError.selection(client.name, name, matches.map(\.directoryURL))
            }
        }
        try Task.checkCancellation()
        return commands
    }

    private func command(for target: any Target, output: URL) throws(any Error) -> Command? {
        let directory = target.directoryURL
        let manifest = directory.appending(component: "CMakeLists.txt")
        let headers = (target as? ClangSourceModuleTarget)?.publicHeadersDirectoryURL ?? directory
        let map = headers.appending(component: "module.modulemap")
        let processor = directory.appending(component: "processor")
        let native = root.resolvingSymlinksInPath()
        let eligible = try directory.resolvingSymlinksInPath().lies(in: native) && manifest.isFile && map.isFile
        let files = try eligible ? self.files(in: directory) : []
        let unit = files.contains { ["c", "cc", "cpp", "cxx", "m", "mm"].contains($0.pathExtension) && !$0.lies(in: processor) }
        let package = try unit && files.contains { $0.pathExtension == "h" } ? self.manifest(at: manifest) : nil
        return try package.flatMap { package in
            let local = directory.appending(component: "module.modulemap")
            let seeds = try package.interface(in: files, excluding: local.isFile ? contents(of: local) : "")
            let image = seeds.isEmpty ? nil : package.project
            return try image.map { name in
                let owner = try module(target)
                let modules = try reachable(from: [owner])
                let roots = modules.flatMap { [$0.directory, $0.headers] }.distinct(by: \.filePath)
                let sources = try roots.flatMap { root in root == directory ? files : try self.files(in: root) }.filter { file in
                    file.isHeader || ["CMakeLists.txt", "module.modulemap"].contains(file.lastPathComponent)
                }
                let inputs = sources + maps(for: modules) + seeds + [checkout.appending(path: ".config/cmake/package.cmake")]
                let content = "let interfaceDigestFor\(target.name): UInt64 = 0x@digest@\\nlet libraryNameFor\(target.name) = \"\(name)\""
                return try InterfaceDigest(self, root: native, headers: seeds, reading: inputs).command(target.name, writing: content, to: output)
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
