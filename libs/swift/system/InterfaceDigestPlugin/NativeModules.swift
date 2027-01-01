private import Darwin
internal import Foundation
internal import PackagePlugin
internal import System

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
    fileprivate enum ID: Hashable {
        case target(String)
        case installed(FilePath)
    }

    let target: (any Target)?
    let directory: URL
    let name: String
    let maps: [URL]
    let uses: [String]
    let excluded: [URL]

    fileprivate var id: ID { target.map { .target($0.id) } ?? .installed(directory.location) }
    var clang: ClangSourceModuleTarget? { target as? ClangSourceModuleTarget }
    var headers: URL { clang?.publicHeadersDirectoryURL ?? directory }
    var map: URL? { maps.first { $0.deletingLastPathComponent().location == headers.location } }
    var search: [URL] { (clang?.headerSearchPaths ?? []).map { directory.locating($0, as: .isDirectory) } }
    var definitions: [String] { (clang?.preprocessorDefinitions ?? []).map { "-D\($0)" } }
    var flags: [String] { (target as? SystemLibraryTarget)?.compilerFlags ?? [] }
}

private struct Include {
    nonisolated(unsafe) static let reference =
        #/
        (?s)
        (?:
            (?: ^ | [\r\n] ) (?: [^\S\r\n] | /\* .*? \*/ )*+ (?: \# | %: )
              (?: [^\S\r\n] | /\* .*? \*/ )*+ (?: include | import | (?<embed>embed) )
          | \b __has_ (?: include | (?<hasEmbed>embed) )
              (?: [^\S\r\n] | /\* .*? \*/ )*+ \(
        )
        (?: [^\S\r\n] | /\* .*? \*/ )*+ (?: "(?<quoted>[^"\r\n]++)" | <(?<angled>[^>\r\n]++)> )
        | // [^\r\n]* | /\* .*? (?: \*/ | $ )
        | (?: u8? | U | L )? R" (?<delimiter>[^\s()\\]*+) \( .*? \) \k<delimiter> "
        | "(?: \\. | [^"\\\r\n] )*+" | \b [0-9] \w*+ (?: ' \w++ )++ | '(?: \\. | [^'\\\r\n] )*+'
        /#

    let name: FilePath
    let quoted: Bool
    let embedded: Bool
}

private final class Manifest {
    static let filename = "module.modulemap"
    private nonisolated(unsafe) static let token = #/(?s)//[^\r\n]*|/\*.*?(?:\*/|$)|(?<word>"(?:\\.|[^"\\])*+"|[\w$]++|\S)/#
    private nonisolated(unsafe) static let escape = #/(?s)\\(.)/#

    let text: String
    var spellings = Set<URL>()
    lazy var module = {
        let words = unsafe text.spliced.matches(of: Self.token.matchingSemantics(.unicodeScalar)).compactMap { $0.word }
        let declaration = words.indices.first { words[$0] == "module" && words[..<$0].last != "extern" }
        let name = declaration.flatMap { words[$0...].dropFirst().first }.map { String($0) }
        let pairs = zip(words, words.dropFirst())
        let uses = pairs.compactMap { keyword, name in keyword == "use" ? String(name) : nil }.distinct(by: \.self)
        let excluded = zip(words, pairs.dropFirst()).compactMap { keyword, pair -> String? in
            let (kind, path) = pair
            return keyword == "exclude" && kind == "header" && path.first == "\"" ? unsafe String(path.dropFirst().dropLast()).replacing(Self.escape) { $0.1 } : nil
        }
        return (name: name, uses: uses, excluded: excluded)
    }()

    init(_ file: URL) throws(any Error) { text = try String(contentsOf: file, encoding: .utf8) }
}

private enum Search: String, CaseIterable {
    case user = "-I"
    case framework = "-F"
    case system = "-isystem"
    case systemFramework = "-iframework"
    case quoted = "-iquote"
    case after = "-idirafter"
    case resource = "--embed-dir="
    case forced = "-include"

    var tier: Self {
        switch self {
        case .framework: .user
        case .systemFramework: .system
        default: self
        }
    }

    var isFramework: Bool { self == .framework || self == .systemFramework }

    func candidates(for name: String, in directory: URL) -> [URL] {
        switch self {
        case .framework, .systemFramework:
            name.firstIndex(of: "/").map { slash in ["Headers", "PrivateHeaders"].map { directory.appending(path: "\(name[..<slash]).framework/\($0)\(name[slash...])", directoryHint: .notDirectory) }
            } ?? []
        default: [directory.appending(path: name, directoryHint: .notDirectory)]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence {
    func distinct<Key: Hashable>(by key: (Element) -> Key) -> [Element] {
        var seen = Set<Key>()
        return filter { seen.insert(key($0)).inserted }
    }
}

extension Dictionary {
    fileprivate mutating func cached(_ key: Key, reading read: @autoclosure () throws(any Error) -> Value) rethrows -> Value {
        switch self[key] {
        case let value?: return value
        case nil:
            let value = try read()
            updateValue(value, forKey: key)
            return value
        }
    }
}

extension String {
    private nonisolated(unsafe) static let splice = #/\\[^\S\r\n]*(?:\r\n|\n\r|[\r\n])/#

    fileprivate var spliced: Substring {
        let source = trimmingPrefix("\u{FEFF}")
        return source.utf8.contains(UInt8(ascii: "\\")) ? unsafe source.replacing(Self.splice.matchingSemantics(.unicodeScalar).asciiOnlyWhitespace(), with: "") : source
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

    fileprivate var isNative: Bool { self is ClangSourceModuleTarget || self is SystemLibraryTarget }
    var native: [any Target] { members.filter(\.isNative) }
}

extension SwiftSourceModuleTarget {
    func selections(_ prefix: String) -> [String] { compilationConditions.lazy.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.distinct(by: \.self) }
}

extension URL {
    var location: FilePath { FilePath(path(percentEncoded: false)) }
    var filePath: String { location.string }
    var parents: UnfoldFirstSequence<URL> { sequence(first: self) { $0.path() == "/" ? nil : $0.deletingLastPathComponent() } }

    var kind: URLFileResourceType? {
        get throws(any Error) {
            do { return try resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return nil } catch let error
                as CocoaError where (error.underlying as? POSIXError)?.code == .ENOTDIR
            { return nil }
        }
    }

    var isFile: Bool { get throws(PluginError) { try resolvedKind == .regular } }

    var resolvedKind: URLFileResourceType? {
        get throws(PluginError) {
            var status = stat()
            return switch unsafe fstatat(AT_FDCWD, filePath, &status, 0) {
            case 0:
                switch status.st_mode & mode_t(S_IFMT) {
                case mode_t(S_IFREG): .regular
                case mode_t(S_IFDIR): .directory
                default: nil
                }
            default:
                switch Errno(rawValue: errno) {
                case .noSuchFileOrDirectory, .notDirectory: nil
                case .tooManySymbolicLinkLevels: throw .declaration(self, "recursive directory link")
                case let error: throw .declaration(self, "file type (\(error))")
                }
            }
        }
    }

    var isHeader: Bool { ["", "h", "hh", "hpp", "hxx", "h++", "hp", "inl", "inc", "def", "ipp", "tpp"].contains(pathExtension.lowercased()) }
    var isSystem: Bool { pathComponents.contains { name in [".framework", ".sdk", ".xctoolchain"].contains(where: name.hasSuffix) } }

    func locating(_ path: String, as hint: DirectoryHint) -> URL { path.hasPrefix("/") ? URL(filePath: path, directoryHint: hint) : appending(path: path, directoryHint: hint) }

    func lies(in root: URL) -> Bool { location.lexicallyNormalized().starts(with: root.location.lexicallyNormalized()) }
}

extension [URL] {
    var ordered: Self {
        let paths = Dictionary(lazy.map { ([UInt8]($0.filePath.utf8), $0) }, uniquingKeysWith: { first, _ in first })
        return paths.sorted { left, right in left.key.lexicographicallyPrecedes(right.key) }.map(\.value)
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
    private struct Tree: Hashable {
        let directory: FilePath
        let forListing: Bool
        let skippingHidden: Bool
    }

    let checkout: URL
    let dependencies: [Package]
    let packages: [String: Package]
    let visible: [any Target]
    let environment = ProcessInfo.processInfo.environment
    var root: URL { checkout.appending(path: "libs/cpp", directoryHint: .isDirectory) }
    private(set) lazy var path = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { URL(filePath: String($0), directoryHint: .isDirectory) }
    private(set) lazy var cmake = Result { try path.executable("cmake") }

    private var listings: [FilePath: [(name: String, kind: URLFileResourceType)]] = [:]
    private var trees: [Tree: [URL]] = [:]
    private var destinations: [FilePath: URL] = [:]
    private var regular: [FilePath: Bool] = [:]
    private var modules: [String: NativeModule] = [:]
    private var manifests: [FilePath: Manifest] = [:]
    private var directives: [FilePath: [Include]] = [:]
    private lazy var reference = unsafe Include.reference.matchingSemantics(.unicodeScalar).wordBoundaryKind(.simple).asciiOnlyWhitespace()
    private lazy var installed = Result { try Dictionary(grouping: discover(root), by: \.name) }
    private lazy var sharedDirectories = Set(
        ([checkout, root] + dependencies.map(\.directoryURL) + dependencies.flatMap(\.targets).map { $0.directoryURL.deletingLastPathComponent() }).distinct(by: \.location).flatMap { root in
            destination(root).parents.map(\.location)
        })

    init(_ package: Package, for target: any Target) throws(any Error) {
        try Task.checkCancellation()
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
        visible = target.recursiveTargetDependencies.filter(\.isNative)
    }

    func destination(_ url: URL) -> URL { destinations.cached(url.location, reading: url.resolvingSymlinksInPath()) }

    func inputs(_ files: [URL]) -> [URL] {
        let groups = Dictionary(grouping: files.distinct(by: \.location)) { destination($0).location }
        return groups.sorted { left, right in left.key.string.utf8.lexicographicallyPrecedes(right.key.string.utf8) }.flatMap { key, group in
            let physical = destination(group[0])
            let aliases = group.compactMap { file -> URL? in
                let path = file.location
                switch path {
                case key: return nil
                case _ where path.isLexicallyNormal: return file
                default:
                    let alias = URL(filePath: path.lexicallyNormalized().string, directoryHint: .notDirectory)
                    return alias.location != key && destination(alias).location == key ? alias : nil
                }
            }
            return aliases.isEmpty ? [physical] : [physical] + aliases.ordered
        }
    }

    private func listing(_ directory: URL) throws(any Error) -> [(file: URL, kind: URLFileResourceType)] {
        try Task.checkCancellation()
        let physical = destination(directory)
        let key = physical.location
        let children = try listings.cached(
            key,
            reading: FileManager.default.contentsOfDirectory(at: physical, includingPropertiesForKeys: [.fileResourceTypeKey]).map { child in
                switch try child.kind {
                case let kind?: (child.lastPathComponent, kind)
                case nil: throw PluginError.declaration(child, "file type")
                }
            })
        let alias = directory.location != key
        return children.map { name, kind in
            let hint: URL.DirectoryHint = kind == .directory ? .isDirectory : .notDirectory
            let child = directory.appending(component: name, directoryHint: hint)
            let file = alias ? physical.appending(component: name, directoryHint: hint) : child
            destinations[child.location] = kind == .symbolicLink ? destination(file) : file
            return (child, kind)
        }
    }

    func entries(_ directory: URL) throws(any Error) -> [URL] { try listing(directory).map(\.file) }

    func files(in directory: URL, forListing: Bool = false, skippingHidden: Bool = false) throws(any Error) -> [URL] {
        try Task.checkCancellation()
        let tree = Tree(directory: directory.location, forListing: forListing, skippingHidden: skippingHidden)
        func collect() throws(any Error) -> [URL] {
            var pending = [(directory, URLFileResourceType.directory, Set<FilePath>())]
            var files: [URL] = []
            while let (file, kind, ancestors) = pending.popLast() {
                switch try kind == .symbolicLink ? file.resolvedKind : kind {
                case .regular:
                    regular[file.location] = true
                    files.append(file)
                case .directory where forListing && ancestors.contains(destination(file).location): throw PluginError.declaration(file, "recursive directory link")
                case .directory where kind == .directory || forListing:
                    let children = try listing(file)
                    let pruned = forListing && children.contains { $0.file.lastPathComponent == "CMakeCache.txt" }
                    let lineage = forListing ? ancestors.union([destination(file).location]) : ancestors
                    let entries = pruned ? [] : children.filter { !skippingHidden || !$0.file.lastPathComponent.hasPrefix(".") }
                    pending.append(contentsOf: entries.reversed().map { child, type in (child, type, lineage) })
                default: break
                }
            }
            return files
        }
        return try trees.cached(tree, reading: collect())
    }

    func scopedFiles(in directories: [URL], skippingHidden: Bool = false) throws(any Error) -> [URL] {
        let scoped = try directories.distinct(by: \.location).filter { directory in
            let path = destination(directory)
            return try !path.isSystem && !sharedDirectories.contains(path.location) && path.kind == .directory
        }
        return try scoped.flatMap { try files(in: $0, skippingHidden: skippingHidden) }
    }

    func module(_ target: any Target) throws(any Error) -> NativeModule { try modules.cached(target.id, reading: read(target.directoryURL, target: target)) }

    private func document(_ file: URL) throws(any Error) -> Manifest {
        let document = try manifests.cached(destination(file).location, reading: Manifest(file))
        document.spellings.insert(file)
        return document
    }

    func contents(of file: URL) throws(any Error) -> String { try document(file).text }

    private func read(_ directory: URL, target: (any Target)? = nil) throws(any Error) -> NativeModule {
        try Task.checkCancellation()
        let clang = target as? ClangSourceModuleTarget
        let headers = clang?.publicHeadersDirectoryURL ?? directory
        let file = headers.appending(component: Manifest.filename)
        let maps = try [file, directory.appending(component: file.lastPathComponent)].distinct(by: \.location).filter { try $0.kind != nil }
        let parsed = try maps.map { try document($0).module }
        let primary = maps.first?.location == file.location ? parsed.first : nil
        let excluded = zip(maps, parsed).flatMap { url, map in
            let base = url.deletingLastPathComponent()
            return map.excluded.map { base.locating($0, as: .notDirectory) }
        }
        return switch clang?.moduleName ?? primary?.name {
        case let name?: NativeModule(target: target, directory: directory, name: name, maps: maps, uses: primary?.uses ?? [], excluded: excluded)
        case nil: throw PluginError.declaration(file, target?.name ?? "module")
        }
    }

    private func discover(_ directory: URL) throws(any Error) -> [NativeModule] {
        let children = try listing(directory)
        return try children.contains { $0.file.lastPathComponent == Manifest.filename } ? [read(directory)] : children.lazy.filter { $0.kind == .directory }.flatMap { try discover($0.file) }
    }

    func used(by owner: NativeModule) throws(any Error) -> [NativeModule] {
        lazy var direct = owner.target?.native ?? []
        lazy var siblings = owner.target.flatMap { packages[$0.id] }?.targets.filter(\.isNative) ?? []
        return try owner.uses.map { name in
            func matches(_ targets: [any Target]) throws(any Error) -> [NativeModule]? {
                let candidates = targets.lazy.filter { $0 is SystemLibraryTarget || $0.sourceModule?.moduleName == name }
                let matches = try candidates.map(module).filter { $0.name == name }
                return matches.isEmpty ? nil : matches
            }
            let modules = try matches(direct) ?? matches(siblings) ?? matches(visible) ?? installed.get()[name] ?? []
            let unique = modules.distinct { destination($0.map ?? $0.directory).location }
            return switch unique.first {
            case let match? where unique.count == 1: match
            case nil: throw PluginError.declaration(owner.map ?? owner.directory, "use \(name)")
            default: throw PluginError.selection(owner.name, name, unique.map { $0.map ?? $0.directory }.ordered)
            }
        }
    }

    func maps(for modules: [NativeModule]) -> [URL] { modules.flatMap(\.maps).flatMap { manifests[destination($0).location]?.spellings ?? [$0] }.ordered }

    func reachable(from owner: NativeModule) throws(any Error) -> [NativeModule] {
        var pending = [owner]
        var seen = Set<NativeModule.ID>()
        let modules = AnyIterator { pending.popLast() }.lazy.filter { seen.insert($0.id).inserted }
        return try modules.map { current in
            try Task.checkCancellation()
            let children = try (current.target?.native ?? []).map(module) + used(by: current)
            pending.append(contentsOf: children.reversed())
            return current
        }
    }
}

extension NativeModules {
    private enum Language: String, CaseIterable {
        case c = "C_INCLUDE_PATH"
        case metal = "CPLUS_INCLUDE_PATH"
    }

    func compilerEnvironment(including settings: [String]) -> [String: String] {
        let names = Set(Language.allCases.map(\.rawValue) + ["OBJC_INCLUDE_PATH", "CPATH", "MACOSX_DEPLOYMENT_TARGET", "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS"] + settings)
        return environment.filter { names.contains($0.key) }
    }

    private func paths(_ name: String) -> [URL] {
        switch environment[name] {
        case let value? where !value.isEmpty:
            let working = URL.currentDirectory()
            return value.split(separator: ":", omittingEmptySubsequences: false).map { $0.isEmpty ? working : working.locating(String($0), as: .isDirectory) }
        default: return []
        }
    }

    private func references(in file: URL) throws(any Error) -> [Include] {
        let source = try String(decoding: Data(contentsOf: file), as: UTF8.self).spliced
        let matches = source.matches(of: reference)
        return matches.compactMap { match -> Include? in
            let name: Substring? = match.quoted ?? match.angled
            let embedded = match.embed != nil || match.hasEmbed != nil
            return name.map { Include(name: FilePath(String($0)), quoted: match.quoted != nil, embedded: embedded) }
        }
    }

    func includes(from sources: [URL], in directories: [URL], options: [(flag: String, file: URL)] = [], generated: [URL] = []) throws(any Error) -> [URL] {
        try Task.checkCancellation()
        let outputs = Set(generated.map { $0.location.lexicallyNormalized() })
        let parents = Set(outputs.map { $0.removingLastComponent() })
        let flags = options.compactMap { flag, file in Search(rawValue: flag).map { (flag: $0, file: file) } }
        let tiers = Dictionary(grouping: flags, by: \.flag.tier)
        let frameworks = flags.filter { $0.flag.isFramework && !$0.file.isSystem }.map(\.file)
        let user = directories.map { (flag: Search.user, file: $0) } + tiers[.user, default: []] + paths("CPATH").map { (flag: Search.user, file: $0) }
        let assets = tiers[.resource, default: []]
        let embedded = [(flag: Search.resource, file: URL.currentDirectory())] + assets

        func pendingOutput(_ file: URL) -> Bool { !outputs.isEmpty && outputs.contains(file.location.lexicallyNormalized()) }

        func opened(_ file: URL) throws(any Error) -> Bool {
            let location = file.location
            lazy var path = location.lexicallyNormalized()
            return try !parents.isEmpty && parents.contains(where: path.starts(with:)) ? outputs.contains(path) : regular.cached(location, reading: file.isFile)
        }

        let groups = Dictionary(grouping: sources.filter { !pendingOutput($0) }) { $0.pathExtension == "metal" ? Language.metal : .c }
        return try groups.flatMap { language, units -> [URL] in
            let inherited = paths(language.rawValue).map { (flag: Search.system, file: $0) }
            let late = tiers[.system, default: []] + inherited + tiers[.after, default: []]
            let overrides = Set(late.filter { !$0.flag.isFramework }.map { destination($0.file).location })
            let roots = user.filter { overrides.isEmpty || $0.flag.isFramework || !overrides.contains(destination($0.file).location) } + late
            let quoted = tiers[.quoted, default: []] + roots

            func resolve(_ reference: Include, beside file: URL) throws(any Error) -> URL? {
                let name = reference.name.string
                let absolute = reference.name.isAbsolute
                let local = absolute || reference.quoted ? [file.deletingLastPathComponent().locating(name, as: .notDirectory)] : []
                let search = reference.embedded ? (reference.quoted ? embedded : assets) : (reference.quoted ? quoted : roots)
                let candidates = (absolute ? [] : search).lazy.flatMap { flag, directory in flag.candidates(for: name, in: directory) }
                return try local.first(where: opened) ?? candidates.first(where: opened)
            }

            var pending = units.map { ($0, Set<FilePath>()) }
            var visited = Set<FilePath>()
            var reached = Set<URL>()
            while let (file, ancestors) = pending.popLast() {
                try Task.checkCancellation()
                let physical = destination(file)
                let key = physical.location
                let scan = !ancestors.contains(key) && visited.insert(file.location).inserted && (!physical.isSystem || frameworks.contains(where: file.lies(in:)))
                let includes = try scan ? directives.cached(key, reading: references(in: file)) : []
                let hits = try includes.compactMap { reference in
                    try resolve(reference, beside: reference.embedded ? physical : file).flatMap { path in pendingOutput(path) ? nil : (file: path, embedded: reference.embedded) }
                }
                reached.formUnion(hits.map(\.file))
                let lineage = ancestors.union([key])
                pending.append(contentsOf: hits.lazy.filter { !$0.embedded }.map { ($0.file, lineage) })
            }
            return Array(reached)
        }.ordered
    }
}

extension NativeModule {
    func options(metal: Bool = true) throws(PluginError) -> [(flag: String, file: URL)] {
        let ignored: Set<String> = ["-D", "-U", "-x", "-Xclang", "-Xpreprocessor", "-Xassembler", "-Xlinker", "-isysroot", "-o", "-include-pch", "-iframeworkwithsysroot", "-isystem-after"]
        let words = sequence(state: flags[...]) { remaining in
            remaining.popFirst().map { word in
                let skip = ignored.contains(word)
                let option = skip ? nil : Search.allCases.first { word.hasPrefix($0.rawValue) }
                let separate = skip || option?.rawValue == word && option != .resource
                let path = separate ? remaining.popFirst() : option.map { String(word.dropFirst($0.rawValue.count)) }
                return (word: word, option: option, path: path)
            }
        }
        let options = words.prefix { $0.word != "--" }.compactMap { argument in argument.option.map { ($0, argument.path) } }
        return try options.map { option, path throws(PluginError) in
            let flag = metal && option == .user ? Search.system : option
            return switch path {
            case let path? where !path.isEmpty: (flag.rawValue, directory.locating(path, as: option == .forced ? .notDirectory : .isDirectory))
            default: throw .declaration(directory, option.rawValue)
            }
        }
    }
}
