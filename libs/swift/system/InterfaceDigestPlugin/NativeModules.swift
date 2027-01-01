internal import Foundation
internal import PackagePlugin

// --- [TYPES] ---------------------------------------------------------------------------

enum PluginError: Error, CustomStringConvertible {
    case selection(String, String, [URL])
    case declaration(URL, String)
    case tool(String, [URL])

    var description: String {
        switch self {
        case .selection(let client, let name, let paths): "\(client) needs one eligible module named '\(name)'. Candidate paths \(paths.map(\.filePath))"
        case .declaration(let file, let name): "Cannot resolve \(name) in \(file.filePath)"
        case .tool(let name, let paths): "Cannot find executable \(name) in \(paths.map(\.filePath).joined(separator: ":"))"
        }
    }
}

struct NativeModule {
    let target: (any Target)?
    let directory: URL
    let name: String
    let maps: [URL]
    let uses: [String]
    let excluded: [URL]

    var clang: ClangSourceModuleTarget? { target as? ClangSourceModuleTarget }
    var headers: URL { clang?.publicHeadersDirectoryURL ?? directory }
    var map: URL? { maps.first { $0.deletingLastPathComponent().filePath == headers.filePath } }
    var search: [URL] { (clang?.headerSearchPaths ?? []).map { URL(filePath: $0, directoryHint: .isDirectory, relativeTo: directory).absoluteURL } }
    var definitions: [String] { (clang?.preprocessorDefinitions ?? []).map { "-D\($0)" } }
    var flags: [String] { (target as? SystemLibraryTarget)?.compilerFlags ?? [] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence {
    func distinct<Key: Hashable>(by key: (Element) -> Key) -> [Element] {
        var seen = Set<Key>()
        return filter { seen.insert(key($0)).inserted }
    }
}

extension Target {
    var members: [any Target] {
        dependencies.flatMap { dependency -> [any Target] in
            switch dependency {
            case .target(let member): [member]
            case .product(let product): product.targets
            @unknown default: []
            }
        }.distinct(by: \.id)
    }

    var native: [any Target] { members.filter { $0 is ClangSourceModuleTarget || $0 is SystemLibraryTarget } }
}

extension SwiftSourceModuleTarget {
    func selections(_ prefix: String) -> [String] { compilationConditions.lazy.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.distinct(by: \.self) }
}

extension URL {
    var filePath: String {
        let path = path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    var parents: UnfoldFirstSequence<URL> { sequence(first: self) { $0.pathComponents.count > 1 ? $0.deletingLastPathComponent() : nil } }

    var kind: URLFileResourceType? {
        get throws(any Error) { do { return try resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return nil } }
    }

    var isFile: Bool { get throws(any Error) { try resolvingSymlinksInPath().kind == .regular } }
    var isHeader: Bool { ["", "h", "hh", "hpp", "hxx", "h++", "hp", "inl", "inc", "def", "ipp", "tpp"].contains(pathExtension.lowercased()) }
    var isSystem: Bool { pathComponents.contains { name in [".framework", ".sdk", ".xctoolchain"].contains(where: name.hasSuffix) } }

    func lies(in root: URL) -> Bool { pathComponents.starts(with: root.pathComponents) }
}

extension [URL] {
    var ordered: Self { distinct { Data($0.filePath.utf8) }.sorted { left, right in left.filePath.utf8.lexicographicallyPrecedes(right.filePath.utf8) } }

    var inputs: Self {
        let paths = distinct { Data($0.filePath.utf8) }
        return (paths + paths.map { $0.resolvingSymlinksInPath() }).ordered
    }

    func executable(_ name: String) throws(any Error) -> URL {
        let file = try lazy.map { $0.appending(component: name) }.first { try FileManager.default.isExecutableFile(atPath: $0.filePath) && $0.isFile }
        return switch file {
        case let file?: file
        case nil: throw PluginError.tool(name, self)
        }
    }
}

final class NativeModules {
    let checkout: URL
    let dependencies: [Package]
    let packages: [String: Package]
    let visible: [any Target]
    let environment = ProcessInfo.processInfo.environment
    var root: URL { checkout.appending(path: "libs/cpp", directoryHint: .isDirectory) }
    private(set) lazy var path = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { URL(filePath: String($0), directoryHint: .isDirectory) }
    private(set) lazy var cmake = Result { try path.executable("cmake") }

    private var listings: [URL: [URL]] = [:]
    private var modules: [String: NativeModule] = [:]
    private var bindings: [String: [NativeModule]] = [:]
    private var texts: [URL: String] = [:]
    private var aliases: [URL: Set<URL>] = [:]
    private var directives: [URL: [(quoted: Bool, name: String)]] = [:]
    private var physical: [String: [NativeModule]]?
    private lazy var sharedDirectories = Set(
        ([checkout, root] + dependencies.map(\.directoryURL) + dependencies.flatMap(\.targets).map { $0.directoryURL.deletingLastPathComponent() }).distinct(by: \.filePath).flatMap { root in
            root.resolvingSymlinksInPath().parents.map(\.filePath)
        })

    init(_ package: Package, for target: any Target) throws(any Error) {
        let source = URL(filePath: #filePath, directoryHint: .notDirectory).resolvingSymlinksInPath()
        let manifest = try source.isFile ? source.deletingLastPathComponent().parents.first { try $0.appending(component: "Package.swift").isFile } : nil
        checkout =
            switch manifest {
            case let directory?: directory
            case nil: throw PluginError.declaration(source, "Package.swift")
            }
        var visited = Set([package.id])
        let levels = sequence(first: [package]) { level in
            let next = level.flatMap(\.dependencies).map(\.package).filter { visited.insert($0.id).inserted }
            return next.isEmpty ? nil : next
        }
        dependencies = Array(levels.joined())
        packages = Dictionary(dependencies.flatMap { owner in (owner.targets + owner.products.flatMap(\.targets)).map { ($0.id, owner) } }, uniquingKeysWith: { owner, _ in owner })
        visible = target.recursiveTargetDependencies.filter { $0 is ClangSourceModuleTarget || $0 is SystemLibraryTarget }
    }

    func entries(_ directory: URL) throws(any Error) -> [URL] {
        try Task.checkCancellation()
        let resolved = directory.resolvingSymlinksInPath()
        let files = try listings[resolved] ?? FileManager.default.contentsOfDirectory(at: resolved, includingPropertiesForKeys: [.fileResourceTypeKey], options: [])
        listings[resolved] = files
        return files.first?.deletingLastPathComponent().filePath == directory.filePath
            ? files : files.map { directory.appending(component: $0.lastPathComponent, directoryHint: $0.hasDirectoryPath ? .isDirectory : .notDirectory) }
    }

    func files(in directory: URL, forListing: Bool = false, skippingHidden: Bool = false) throws(any Error) -> [URL] {
        var active = Set<String>()
        func visit(_ folder: URL, at physical: URL) throws(any Error) -> [URL] {
            active.insert(physical.filePath)
            defer { active.remove(physical.filePath) }
            let children = try entries(folder).filter { !skippingHidden || !$0.lastPathComponent.hasPrefix(".") }
            return try forListing && children.contains { $0.lastPathComponent == "CMakeCache.txt" }
                ? []
                : children.flatMap { child -> [URL] in
                    switch try child.kind {
                    case .directory: return try visit(child, at: physical.appending(component: child.lastPathComponent, directoryHint: .isDirectory))
                    case .regular: return [child]
                    case .symbolicLink:
                        let resolved = child.resolvingSymlinksInPath()
                        return switch try resolved.kind {
                        case .directory where forListing && active.contains(resolved.filePath): throw PluginError.declaration(child, "recursive directory link")
                        case .directory where forListing: try visit(child, at: resolved)
                        case .regular: [child]
                        default: []
                        }
                    case nil: throw PluginError.declaration(child, "file type")
                    default: return []
                    }
                }
        }
        return try visit(directory, at: directory.resolvingSymlinksInPath())
    }

    func scopedFiles(in directories: [URL], skippingHidden: Bool = false) throws(any Error) -> [URL] {
        let scoped = try directories.distinct(by: \.filePath).filter { directory in
            let path = directory.resolvingSymlinksInPath()
            return try !path.isSystem && !sharedDirectories.contains(path.filePath) && path.kind == .directory
        }
        return try scoped.flatMap { try files(in: $0, skippingHidden: skippingHidden) }
    }

    func module(_ target: any Target) throws(any Error) -> NativeModule {
        let result = try modules[target.id] ?? read(target.directoryURL, target: target)
        modules[target.id] = result
        return result
    }

    func contents(of file: URL) throws(any Error) -> String {
        let key = file.resolvingSymlinksInPath()
        aliases[key, default: []].insert(file)
        let text = try texts[key] ?? String(contentsOf: file, encoding: .utf8)
        texts[key] = text
        return text
    }

    private func read(_ directory: URL, target: (any Target)? = nil) throws(any Error) -> NativeModule {
        let clang = target as? ClangSourceModuleTarget
        let headers = clang?.publicHeadersDirectoryURL ?? directory
        let file = headers.appending(component: "module.modulemap")
        let maps = try [file, directory.appending(component: "module.modulemap")].distinct(by: \.filePath).filter { try $0.kind != nil }
        let map = maps.first { $0.filePath == file.filePath }
        func stripped(_ url: URL) throws(any Error) -> String {
            try contents(of: url).replacing(#/\/\*(?s:.*?)\*\/|\/\/[^\n]*|"(?:\\.|[^"\\])*"/#) { token in token.output.hasPrefix("\"") ? String(token.output) : " " }
        }
        let text = try map.map(stripped) ?? ""
        let declarations = text.replacing(#/"(?:\\.|[^"\\])*"/#, with: " ")
        let name = clang?.moduleName ?? declarations.firstMatch(of: /\bmodule\s+(\w+)/).map { String($0.1) }
        let uses = declarations.matches(of: /\buse\s+(\w+)/).map { String($0.1) }
        let excluded = try maps.flatMap { url in
            let source = try url == map ? text : stripped(url)
            return source.matches(of: #/\bexclude\s+header\s+"((?:\\.|[^"\\])+)"/#).map { match in url.deletingLastPathComponent().appending(path: String(match.1).replacing(/\\(.)/) { String($0.1) })
            }
        }
        return switch name {
        case let name?: NativeModule(target: target, directory: directory, name: name, maps: maps, uses: uses, excluded: excluded)
        case nil: throw PluginError.declaration(file, target?.name ?? "module")
        }
    }

    private func installed(_ name: String) throws(any Error) -> [NativeModule] {
        func discover(_ directory: URL) throws(any Error) -> [NativeModule] {
            let children = try entries(directory)
            let map = children.first { $0.lastPathComponent == "module.modulemap" }
            return try map != nil ? [read(directory)] : children.filter { try $0.kind == .directory }.flatMap(discover)
        }
        let index = try physical ?? Dictionary(grouping: discover(root), by: \.name)
        physical = index
        return index[name] ?? []
    }

    func used(by owner: NativeModule) throws(any Error) -> [NativeModule] {
        let key = owner.target?.id ?? owner.directory.filePath
        let siblings = owner.target.flatMap { packages[$0.id] }?.targets.filter { $0 is ClangSourceModuleTarget || $0 is SystemLibraryTarget } ?? []
        let result =
            try bindings[key]
            ?? owner.uses.distinct(by: \.self).map { name in
                func binding(_ groups: ArraySlice<[any Target]>) throws(any Error) -> [NativeModule] {
                    try groups.first.map { group in
                        let matches = try group.filter { target in target is SystemLibraryTarget || target.sourceModule?.moduleName == name }.map(module).filter { $0.name == name }
                        return try matches.isEmpty ? binding(groups.dropFirst()) : matches
                    } ?? installed(name)
                }
                let matches = try binding([owner.target?.native ?? [], siblings, visible])
                let locations = matches.distinct { module in (module.map ?? module.directory).resolvingSymlinksInPath() }
                return switch locations.count {
                case 1: locations[0]
                default: throw PluginError.declaration(owner.map ?? owner.directory, name)
                }
            }
        bindings[key] = result
        return result
    }

    func maps(for modules: [NativeModule]) -> [URL] { modules.flatMap(\.maps).flatMap { aliases[$0.resolvingSymlinksInPath(), default: []] } }

    func reachable(from owner: NativeModule) throws(any Error) -> [NativeModule] {
        var visited = Set<String>()
        var roots = Set<URL>()
        func visit(_ module: NativeModule) throws(any Error) -> [NativeModule] {
            let fresh = module.target.map { visited.insert($0.id).inserted } ?? roots.insert(module.directory).inserted
            return try fresh ? [module] + ((module.target?.native ?? []).map(self.module) + used(by: module)).flatMap(visit) : []
        }
        return try visit(owner)
    }
}

extension NativeModules {
    private static let systemPaths = ["C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH"]

    func compilerEnvironment(including settings: [String]) -> [String: String] {
        let names = Set(Self.systemPaths + ["CPATH", "MACOSX_DEPLOYMENT_TARGET", "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS"] + settings)
        return environment.filter { names.contains($0.key) }
    }

    func includes(from sources: [URL], in directories: [URL], options: [(flag: String, file: URL)] = [], generated: [URL] = []) throws(any Error) -> [URL] {
        func paths(_ name: String) -> [URL] { environment[name]?.split(separator: ":", omittingEmptySubsequences: false).map { URL(filePath: String($0), directoryHint: .isDirectory) } ?? [] }
        let system = options.filter { $0.flag == "-isystem" }.map(\.file) + Self.systemPaths.flatMap(paths)
        let overrides = Set(system.map(\.filePath))
        let flags = options.filter { $0.flag == "-I" || $0.flag == "-F" }
        let search = directories.map { (flag: "-I", file: $0) } + flags + paths("CPATH").map { (flag: "-I", file: $0) }
        let user = search.filter { $0.flag == "-F" || !overrides.contains($0.file.filePath) }
        let roots = user + system.map { (flag: "-isystem", file: $0) }
        let frameworks = flags.filter { $0.flag == "-F" && !$0.file.isSystem }.map(\.file)
        let outputs = Set(generated.map(\.filePath))
        let parents = Set(generated.map { $0.deletingLastPathComponent() })
        var reached = Set<URL>()
        var active = Set<URL>()
        var lookup: [URL: Bool] = [:]

        func opened(_ file: URL) throws(any Error) -> Bool {
            let exists = try lookup[file] ?? (parents.contains(where: file.lies) ? outputs.contains(file.filePath) : file.isFile)
            lookup[file] = exists
            return exists
        }

        func visit(_ files: [URL]) throws(any Error) {
            let unseen = files.lazy.filter { !outputs.contains($0.filePath) && reached.insert($0).inserted }
            let sources = unseen.map { ($0, $0.resolvingSymlinksInPath()) }.filter { file, physical in (!physical.isSystem || frameworks.contains(where: file.lies)) && !active.contains(physical) }
            try sources.forEach { file, physical in
                active.insert(physical)
                defer { active.remove(physical) }
                try Task.checkCancellation()
                let names =
                    try directives[physical]
                    ?? String(decoding: Data(contentsOf: file), as: UTF8.self).matches(of: #/(?m)(?:^[ \t]*#[ \t]*(?:include|import)|__has_include\s*\()\s*(["<])([^">\n]+)[">]/#).map { match in
                        (quoted: match.1 == "\"", name: String(match.2))
                    }
                directives[physical] = names
                let includes = try names.compactMap { quoted, name -> URL? in
                    let slash = name.firstIndex(of: "/")
                    let paths = quoted ? [(flag: "-I", file: file.deletingLastPathComponent())] + roots : roots
                    let candidates = paths.lazy.flatMap { flag, root -> [URL] in
                        switch (flag, slash) {
                        case ("-F", let index?): ["Headers", "PrivateHeaders"].map { root.appending(path: "\(name[..<index]).framework/\($0)\(name[index...])", directoryHint: .notDirectory) }
                        case ("-F", nil): []
                        default: [root.appending(path: name, directoryHint: .notDirectory)]
                        }
                    }
                    return try slash == name.startIndex ? CollectionOfOne(URL(filePath: name, directoryHint: .notDirectory)).first(where: opened) : candidates.first(where: opened)
                }
                try visit(includes)
            }
        }

        try visit(sources)
        return lookup.filter { $0.value && !outputs.contains($0.key.filePath) }.map(\.key).ordered
    }
}

extension NativeModule {
    func options(metal: Bool = true) throws(PluginError) -> [(flag: String, file: URL)] {
        let words = flags
        let search = ["-isystem", "-I", "-F", "-include"]
        let positions = sequence(first: words.startIndex) { index in index < words.endIndex ? index + (search.contains(words[index]) ? 2 : 1) : nil }.prefix { $0 < words.endIndex }
        let parsed = positions.compactMap { index in search.first(where: words[index].hasPrefix).map { (index, $0) } }
        return try parsed.map { index, option throws(PluginError) in
            let word = words[index]
            let path = word == option ? words.dropFirst(index + 1).first : String(word.dropFirst(option.count))
            return switch path {
            case let path? where !path.isEmpty:
                (metal && option == "-I" ? "-isystem" : option, URL(filePath: path, directoryHint: option == "-include" ? .notDirectory : .isDirectory, relativeTo: directory).absoluteURL)
            default: throw .declaration(directory, option)
            }
        }
    }
}
