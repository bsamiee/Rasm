private import Darwin
internal import Foundation
internal import PackagePlugin
private import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    fileprivate var isAppleDouble: Bool { lastPathComponent.hasPrefix("._") }
    fileprivate var isListingMetadata: Bool { lastPathComponent == "module.modulemap" || ["json", "jq"].contains(pathExtension) }
}

extension NativeModule {
    fileprivate static let parameters = "ParametersLayout"
    fileprivate var isProvider: Bool { name == Self.parameters && target is SystemLibraryTarget }

    fileprivate func declaration(_ access: String) throws(PluginError) -> String {
        try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer throws(PluginError) in
            switch unsafe realpath(headers.filePath, buffer.baseAddress) {
            case nil:
                let cause = Errno(rawValue: errno)
                throw .declaration(headers, "\(name) (\(cause))")
            case let path?: return unsafe "\(access) import \(name)\t\(String(platformString: path))"
            }
        }
    }
}

extension NativeModules {
    fileprivate var includeTargets: Set<String> {
        Set(
            dependencies.flatMap { package -> [String] in
                let exported = package.products.first { $0.name == "NativeHeaders" && $0.targets.count == 1 }
                let members = exported?.targets ?? package.products.flatMap(\.targets).filter { $0.name == "NativeHeaders" }
                let supplier =
                    !members.isEmpty
                    && (package.targets.contains { $0.name == NativeModule.parameters && $0 is SystemLibraryTarget } || package.directoryURL.resolvingSymlinksInPath().filePath == checkout.filePath)
                return supplier ? members.compactMap { ($0 as? ClangSourceModuleTarget)?.id } : []
            })
    }

    fileprivate func selections(for client: SwiftSourceModuleTarget, excluding includes: Set<String>, writingTo volume: URL) throws(any Error) -> [NativeModule] {
        let clients = [client] + client.recursiveTargetDependencies.compactMap { $0 as? SwiftSourceModuleTarget }.distinct(by: \.id)
        let requests = clients.map { (owner: $0, names: $0.selections("PRESETS_")) }
        let explicit = try requests.filter { !$0.names.isEmpty }.flatMap { owner, names -> [(owner: SwiftSourceModuleTarget, layout: NativeModule)] in
            let requested = Set(names)
            let candidates = owner.native.filter { !includes.contains($0.id) && ($0.sourceModule.map { requested.contains($0.moduleName) } ?? true) }
            let layouts = try Dictionary(grouping: candidates.map(module).filter { !$0.isProvider }, by: \.name)
            return try names.map { name in
                let matches = layouts[name, default: []]
                return switch matches.count {
                case 1 where !name.isEmpty: (owner, matches[0])
                default: throw PluginError.selection(owner.name, name, matches.map(\.directory))
                }
            }
        }
        lazy var reserved = includes.union(requests.dropFirst().lazy.filter(\.names.isEmpty).flatMap(\.owner.native).map(\.id)).union(explicit.compactMap(\.layout.target?.id))
        let candidates = requests[0].names.isEmpty ? client.native.filter { $0 is ClangSourceModuleTarget && !reserved.contains($0.id) } : []
        let claims = try explicit + candidates.map { (owner: client, layout: try module($0)) }
        let sensitive =
            try claims.count < 2 || (volume.parents.first { try $0.kind == .directory }?.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames ?? true)
        let groups = Dictionary(grouping: claims) { sensitive ? $0.layout.name : $0.layout.name.lowercased() }
        let conflict = groups.lazy.filter { $0.value.count > 1 }.min { first, second in first.key < second.key }?.value
        return switch conflict {
        case let group?: throw PluginError.selection(group.map(\.owner.name).joined(separator: ", "), group[0].layout.name, group.map(\.layout.directory))
        case nil: claims.filter { $0.owner.id == client.id }.map(\.layout)
        }
    }

    fileprivate func commands(for target: any Target, context: PluginContext, owners: [NativeModule], excluding includes: Set<String>) throws(any Error) -> [Command] {
        lazy var members = target.members
        lazy var fallback = Result { try members.filter { $0 is SystemLibraryTarget }.map(self.module).filter(\.isProvider) }
        let outputs = try owners.map { layout in
            let modules = try reachable(from: layout)
            let bound = modules.filter(\.isProvider)
            let providers = try bound.isEmpty ? fallback.get() : bound
            return switch providers.count {
            case 1: (layout: layout, modules: bound.isEmpty ? modules + providers : modules, provider: providers[0])
            default: throw PluginError.selection(layout.name, NativeModule.parameters, providers.map(\.directory))
            }
        }
        let providers = outputs.map(\.provider).distinct(by: \.target?.id)
        let (provider, package): (NativeModule, Package) =
            switch providers.first?.target.flatMap({ packages[$0.id] }) {
            case let package? where providers.count == 1: (providers[0], package)
            default: throw PluginError.selection(target.name, NativeModule.parameters, providers.map(\.directory))
            }

        let swift = target as? SwiftSourceModuleTarget
        lazy var available = Set(members.lazy.map(\.id)).subtracting(includes)
        let rendering = swift.flatMap { client in
            package.targets.lazy.compactMap { $0 as? SwiftSourceModuleTarget }.first { $0.name == "Rendering" && ($0.id == client.id || available.contains($0.id)) }
        }
        let owner = target.id == rendering?.id
        let imports = owner ? [] : rendering.map { ["public import \($0.moduleName)"] } ?? []
        let shared = rendering != nil && package.id == context.package.id && swift?.compilationConditions.contains("PACKAGE_RECORDS") == true
        let attribute = owner || shared ? "" : "@retroactive "
        let protocols = rendering == nil ? "" : "\(attribute)NativeRecord\n@unsafe \(attribute)ListedRecord\n\(attribute)NativeChoice"
        let folder = context.pluginWorkDirectoryURL
        let script = provider.directory.appending(path: "listing/listing.sh", directoryHint: .notDirectory)
        let generator = script.resolvingSymlinksInPath().deletingLastPathComponent()
        let parameters = generator.deletingLastPathComponent()
        let base = parameters.deletingLastPathComponent().deletingLastPathComponent()
        let tools = package.directoryURL.appending(path: ".cache/listing-tools", directoryHint: .notDirectory)
        let farm = try tools.kind == nil ? [] : [tools.appending(component: "bin", directoryHint: .isDirectory)]
        let search = farm.isEmpty ? path : farm
        let bash = try search.executable("bash")
        let jq = try search.executable("jq")
        let clang = try search.executable("clang")
        let config = try farm.map { directory in
            let file = directory.appending(component: "clang.cfg", directoryHint: .notDirectory)
            return switch try file.resolvingSymlinksInPath().kind {
            case .regular where FileManager.default.isReadableFile(atPath: file.filePath): file
            default: throw PluginError.declaration(file, "clang")
            }
        }
        let templates = try entries(generator).filter { file in !file.isAppleDouble && (file.pathExtension == "jq" || swift != nil && file.lastPathComponent == "measurements.c.in") }
        let measurements = templates.filter { $0.pathExtension == "in" }
        let host = URL(filePath: "/usr/bin/env")
        let sdk =
            try (environment["SDKROOT"].flatMap { $0.hasPrefix("/") ? URL(filePath: $0, directoryHint: .isDirectory) : nil }).map { sdk in
                try ["SDKSettings.json", "System/Library/CoreServices/SystemVersion.plist"].map { sdk.appending(path: $0, directoryHint: .notDirectory) }.filter { try $0.isFile }
            } ?? [URL(filePath: "/usr/bin/xcrun")]
        let inputs = [host, bash, jq, clang, script] + templates + config + sdk
        let platforms = ["DRIVERKIT", "IPHONEOS", "TVOS", "WATCHOS", "XROS"].map { "\($0)_DEPLOYMENT_TARGET" }
        let settings = ["DECLARATIONS", "DEPFILE", "DIGEST", "EXPORTS", "IMPORTS", "PROTOCOLS", "PACKAGE_RECORDS", "PACKAGE_ROOTS"].map { "LISTING_\($0)" }
        let clear = (platforms + settings + ["INTERFACE_DIGEST"]).flatMap { ["-u", $0] }
        let hostSettings = compilerEnvironment(including: ["ARCHS"])
        let variables = [
            "PATH=\((farm + path).map(\.filePath).joined(separator: ":"))", "TMPDIR=\(folder.filePath)", "LISTING_SWIFTPM=1", "LISTING_JQ=\(jq.filePath)", "LISTING_CLANG=\(clang.filePath)"
        ]
        let configured = config.flatMap { ["--no-default-config", "--config=\($0.filePath)"] }
        let includeRoots = visible.compactMap { $0 as? ClangSourceModuleTarget }.filter { includes.contains($0.id) && packages[$0.id]?.id == package.id }.compactMap(\.publicHeadersDirectoryURL)
        let excluded = Set(includeRoots.map { $0.resolvingSymlinksInPath().filePath })
        func participating(_ module: NativeModule) -> Bool { module.target.map { !includes.contains($0.id) } ?? true }
        func location(_ path: URL) -> (logical: URL, resolved: URL) { (path, path.resolvingSymlinksInPath()) }
        return try outputs.enumerated().map { index, request in
            try Task.checkCancellation()
            let layout = request.layout
            let modules = request.modules
            let roots = ([layout.headers] + layout.search + modules.dropFirst().map(\.headers) + includeRoots).distinct(by: \.filePath).map(location)
            let supplied = try [layout.directory, parameters] + used(by: layout).filter { participating($0) && !$0.isProvider }.map(\.directory)
            let packages = supplied.map(location).distinct(by: \.resolved.filePath)
            let lenders = packages.dropFirst().filter { $0.resolved.filePath != parameters.filePath }.map(\.logical.filePath)
            let paths = Set(packages.map(\.resolved.filePath))
            let locations = (modules.filter(participating).map(\.directory) + [parameters]).distinct(by: \.filePath).map(location)
            let selected = try locations.flatMap { logical, resolved in try files(in: logical, forListing: paths.contains(resolved.filePath)) }
            let options = try modules.flatMap { try $0.options(metal: false) }
            let search = options.filter { ["-I", "-iquote", "-isystem", "-idirafter"].contains($0.flag) }.map { location($0.file) }
            let extra = (search + roots).filter { path, resolved in !excluded.contains(resolved.filePath) && !locations.contains { path.lies(in: $0.logical) && resolved.lies(in: $0.resolved) } }
            let candidates = try (selected + scopedFiles(in: extra.map(\.logical))).filter { file in
                !file.isAppleDouble && (["", "h", "inc", "def"].contains(file.pathExtension) || swift != nil && file.isListingMetadata)
            }
            let includePaths = roots.filter { $0.resolved.filePath != base.filePath }.map(\.logical) + [base]
            let headers = candidates.filter { $0.pathExtension == "h" }
            let forced = options.filter { $0.flag == "-include" }.map(\.file)
            let reached = try self.includes(from: headers + forced + measurements, in: [], options: options + includePaths.map { ("-I", $0) })
            let (filename, assignments, documents): (String, [String], [URL]) =
                try swift.map { _ in
                    let direct = modules.dropFirst().filter { module in module.target.map { available.contains($0.id) } ?? false }
                    let declarations = try [layout.declaration("public")] + imports + direct.map { try $0.declaration("internal") }
                    let records = shared ? ["LISTING_PACKAGE_RECORDS=1"] + (owner && index == 0 ? ["LISTING_PACKAGE_ROOTS=parameter_step"] : []) : []
                    let settings = ["LISTING_IMPORTS=\(declarations.joined(separator: "\n"))", "LISTING_PROTOCOLS=\(protocols)"] + records
                    let links = try headers.filter { try $0.kind == .symbolicLink }
                    let homes = packages.map(\.resolved) + (links + forced + reached).flatMap { file in [file.deletingLastPathComponent(), file.resolvingSymlinksInPath().deletingLastPathComponent()] }
                    let outside = Set(homes).subtracting(candidates.lazy.map { $0.deletingLastPathComponent() })
                    let adjacent = try Array(outside).ordered.flatMap(entries).filter { file in try !file.isAppleDouble && file.isListingMetadata && file.isFile }
                    let maps = try includePaths.map { $0.appending(component: "module.modulemap", directoryHint: .notDirectory) }.filter { try $0.isFile }
                    return ("\(layout.name)Presets.swift", settings, maps + adjacent)
                } ?? ("limits.cpp", [], [])
            let output = folder.appending(component: filename, directoryHint: .notDirectory)
            let arguments = [bash.filePath, script.filePath, output.filePath, roots.map(\.logical.filePath).joined(separator: ";"), layout.directory.filePath]
            let flags = layout.definitions + modules.flatMap(\.flags) + configured
            let reading = inputs + maps(for: modules) + candidates + forced + reached + documents
            return Command.buildCommand(
                displayName: "Generate \(output.lastPathComponent) from \(layout.name)", executable: host, arguments: clear + variables + assignments + arguments + lenders + ["--"] + flags,
                environment: hostSettings, inputFiles: self.inputs(reading), outputFiles: [output])
        }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct PresetsPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(any Error) -> [Command] {
        let graph = try NativeModules(context.package, for: target)
        let includes = graph.includeTargets
        let owners: [NativeModule] =
            switch target {
            case let swift as SwiftSourceModuleTarget: try graph.selections(for: swift, excluding: includes, writingTo: context.pluginWorkDirectoryURL)
            case let clang as ClangSourceModuleTarget where !includes.contains(clang.id): [try graph.module(clang)]
            default: []
            }
        let commands = try owners.isEmpty ? [] : graph.commands(for: target, context: context, owners: owners, excluding: includes)
        try Task.checkCancellation()
        return commands
    }
}
