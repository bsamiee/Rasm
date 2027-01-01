private import Darwin
internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NativeModule {
    fileprivate func declaration(_ access: String) throws(any Error) -> String {
        switch unsafe realpath(headers.filePath, nil) {
        case nil: throw PluginError.declaration(headers, name)
        case let path?:
            defer { unsafe free(path) }
            return unsafe "\(access) import \(name)\t\(String(cString: path))"
        }
    }
}

extension NativeModules {
    fileprivate var includeTargets: Set<String> {
        let suppliers = dependencies.filter { package in
            package.directoryURL.resolvingSymlinksInPath() == checkout || package.targets.contains { $0.name == "ParametersLayout" && $0 is SystemLibraryTarget }
        }
        return Set(
            suppliers.flatMap { package -> [String] in
                let exported = package.products.first { $0.name == "NativeHeaders" && $0.targets.count == 1 }
                let members = exported?.targets ?? package.products.flatMap(\.targets).filter { $0.name == "NativeHeaders" }
                return members.compactMap { ($0 as? ClangSourceModuleTarget)?.id }
            })
    }

    fileprivate func selections(for client: SwiftSourceModuleTarget, excluding includes: Set<String>, writingTo volume: URL) throws(any Error) -> [NativeModule] {
        let clients = [client] + client.recursiveTargetDependencies.compactMap { $0 as? SwiftSourceModuleTarget }.distinct(by: \.id)
        let requests = clients.map { (owner: $0, names: $0.selections("PRESETS_")) }
        let explicit = try requests.filter { !$0.names.isEmpty }.flatMap { owner, names -> [(owner: SwiftSourceModuleTarget, layout: NativeModule)] in
            let direct = try owner.native.filter { !includes.contains($0.id) }.map(module).filter { !($0.name == "ParametersLayout" && $0.target is SystemLibraryTarget) }
            let layouts = Dictionary(grouping: direct, by: \.name)
            return try names.map { name in
                let matches = layouts[name, default: []]
                return switch matches.count {
                case 1 where !name.isEmpty: (owner, matches[0])
                default: throw PluginError.selection(owner.name, name, matches.map(\.directory))
                }
            }
        }
        let incidental = requests.dropFirst().filter(\.names.isEmpty).flatMap(\.owner.native)
        let reserved = includes.union(incidental.map(\.id)).union(explicit.compactMap(\.layout.target?.id))
        let candidates = requests[0].names.isEmpty ? client.native.filter { $0 is ClangSourceModuleTarget && !reserved.contains($0.id) } : []
        let inferred = try candidates.map { (owner: client, layout: try module($0)) }
        let claims = explicit + inferred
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
        let outputs = try owners.map { owner in
            let modules = try reachable(from: owner)
            let bound = modules.filter { $0.name == "ParametersLayout" && $0.target is SystemLibraryTarget }
            let providers = try bound.isEmpty ? target.native.filter { $0 is SystemLibraryTarget }.map(module).filter { $0.name == "ParametersLayout" } : bound
            return switch providers.count {
            case 1: (owner: owner, modules: bound.isEmpty ? modules + providers : modules, provider: providers[0])
            default: throw PluginError.selection(owner.name, "ParametersLayout", providers.map(\.directory))
            }
        }
        let providers = outputs.map(\.provider).distinct(by: \.target?.id)
        let (provider, package): (NativeModule, Package) =
            switch providers.first?.target.flatMap({ packages[$0.id] }) {
            case let package? where providers.count == 1: (providers[0], package)
            default: throw PluginError.selection(target.name, "ParametersLayout", providers.map(\.directory))
            }

        // --- [GENERATOR]

        let swift = target as? SwiftSourceModuleTarget
        let rendering = package.targets.first { $0.name == "Rendering" && $0 is SwiftSourceModuleTarget }
        let owner = target.id == rendering?.id
        let importer = target.members.contains { $0.id == rendering?.id }
        let shared = (owner || importer) && package.id == context.package.id && swift?.compilationConditions.contains("PACKAGE_RECORDS") == true
        let attribute = owner || shared ? "" : "@retroactive "
        let protocols = owner || importer ? ["\(attribute)NativeRecord", "@unsafe \(attribute)ListedRecord", "\(attribute)NativeChoice"] : []
        let folder = context.pluginWorkDirectoryURL
        let script = provider.directory.appending(path: "listing/listing.sh")
        let tools = package.directoryURL.appending(path: ".cache/listing-tools", directoryHint: .isDirectory)
        let farm = try tools.kind == nil ? [] : [tools.appending(component: "bin", directoryHint: .isDirectory)]
        let search = farm.isEmpty ? path : farm
        let bash = try search.executable("bash")
        let jq = try search.executable("jq")
        let clang = try search.executable("clang")
        let config = try farm.map { directory in
            let file = directory.appending(component: "clang.cfg")
            return switch try file.resolvingSymlinksInPath().kind {
            case .regular where FileManager.default.isReadableFile(atPath: file.filePath): file
            default: throw PluginError.declaration(file, "clang")
            }
        }
        let generator = try entries(script.deletingLastPathComponent()).filter { file in file.pathExtension == "jq" || swift != nil && file.lastPathComponent == "measurements.c.in" }
        let host = URL(filePath: "/usr/bin/env")
        let sdk =
            try (environment["SDKROOT"].flatMap { $0.hasPrefix("/") ? URL(filePath: $0, directoryHint: .isDirectory) : nil }).map { sdk in
                try ["SDKSettings.json", "System/Library/CoreServices/SystemVersion.plist"].map { sdk.appending(path: $0) }.filter { try $0.isFile }
            } ?? [URL(filePath: "/usr/bin/xcrun")]
        let inputs = [host, bash, jq, clang, script] + generator + config + sdk
        let platforms = ["DRIVERKIT", "IPHONEOS", "TVOS", "WATCHOS", "XROS"].map { "\($0)_DEPLOYMENT_TARGET" }
        let settings = ["DECLARATIONS", "DEPFILE", "DIGEST", "EXPORTS", "IMPORTS", "PROTOCOLS", "PACKAGE_RECORDS", "PACKAGE_ROOTS"].map { "LISTING_\($0)" }
        let clear = (platforms + settings + ["INTERFACE_DIGEST"]).flatMap { ["-u", $0] }
        let hostSettings = compilerEnvironment(including: ["ARCHS"])
        let variables = [
            "PATH=\((farm + path).map(\.filePath).joined(separator: ":"))", "TMPDIR=\(folder.filePath)", "LISTING_SWIFTPM=1", "LISTING_JQ=\(jq.filePath)", "LISTING_CLANG=\(clang.filePath)"
        ]
        let configured = config.flatMap { ["--no-default-config", "--config=\($0.filePath)"] }
        let base = script.resolvingSymlinksInPath().deletingLastPathComponent().appending(path: "../../..", directoryHint: .isDirectory).standardizedFileURL
        let available = Set(visible.map(\.id)).subtracting(includes)
        let includeRoots = visible.compactMap { $0 as? ClangSourceModuleTarget }.filter { includes.contains($0.id) && packages[$0.id]?.id == package.id }.compactMap(\.publicHeadersDirectoryURL)

        // --- [INPUTS]

        return try outputs.enumerated().map { index, request in
            let layout = request.owner
            let modules = request.modules
            let roots = ([layout.headers] + layout.search + modules.dropFirst().map(\.headers) + includeRoots).distinct(by: \.filePath)
            let supplied = [layout, provider].map { $0.directory.resolvingSymlinksInPath() }
            let lenders = try used(by: layout).filter { module in module.target.map { !includes.contains($0.id) } ?? true }.map(\.directory).filter { !supplied.contains($0.resolvingSymlinksInPath()) }
                .distinct { $0.resolvingSymlinksInPath() }
            let flags = layout.definitions + modules.flatMap(\.flags) + configured
            let options = try modules.flatMap { try $0.options(metal: false) }
            let search = options.filter { $0.flag == "-I" || $0.flag == "-isystem" }.map(\.file) + roots
            let packages = Set(supplied + lenders.map { $0.resolvingSymlinksInPath() })
            let directories = modules.filter { module in module.target.map { !includes.contains($0.id) } ?? true }.map(\.directory).distinct(by: \.filePath)
            let selected = try directories.flatMap { directory in try self.files(in: directory, forListing: packages.contains(directory.resolvingSymlinksInPath())) }
            let extra = try scopedFiles(in: search.filter { path in !includeRoots.contains(path) && !directories.contains(where: path.lies) })
            let files = (selected + extra).filter { file in
                ["", "h", "inc", "def"].contains(file.pathExtension) || swift != nil && (file.lastPathComponent == "module.modulemap" || ["json", "jq"].contains(file.pathExtension))
            }
            let forced = options.filter { $0.flag == "-include" }.map(\.file)
            let sources = files.filter { $0.pathExtension == "h" } + generator.filter { $0.pathExtension == "in" } + forced
            let provided = roots.filter { $0.resolvingSymlinksInPath().filePath != base.filePath } + [base]
            let reached = try self.includes(from: sources, in: [], options: options + provided.map { ("-I", $0) })
            let (filename, assignments, documents): (String, [String], [URL]) =
                try swift.map { _ in
                    let dependencies = modules.dropFirst().filter { module in module.target.map { available.contains($0.id) } ?? false }
                    let imports = try [layout.declaration("public")] + (importer ? ["public import Rendering"] : []) + dependencies.map { try $0.declaration("internal") }
                    let records = shared ? ["LISTING_PACKAGE_RECORDS=1"] + (owner && index == 0 ? ["LISTING_PACKAGE_ROOTS=parameter_step"] : []) : []
                    let settings = ["LISTING_IMPORTS=\(imports.joined(separator: "\n"))", "LISTING_PROTOCOLS=\(protocols.joined(separator: "\n"))"] + records
                    let homes = supplied + lenders + reached.flatMap { file in [file.deletingLastPathComponent(), file.resolvingSymlinksInPath().deletingLastPathComponent()] }
                    let maps = try provided.map { $0.appending(component: "module.modulemap") }.filter { try $0.isFile }
                    let files = try homes.distinct(by: \.filePath).flatMap(entries).filter { file in try ["json", "jq", "modulemap"].contains(file.pathExtension) && file.isFile }
                    return ("\(layout.name)Presets.swift", settings, maps + files)
                } ?? ("limits.cpp", [], [])
            let output = folder.appending(component: filename)
            let arguments = [bash.filePath, script.filePath, output.filePath, roots.map(\.filePath).joined(separator: ";"), layout.directory.filePath]
            let reading = inputs + maps(for: modules) + files + forced + reached + documents
            return Command.buildCommand(
                displayName: "Generate \(output.lastPathComponent) from \(layout.name)", executable: host,
                arguments: clear + variables + assignments + arguments + lenders.map(\.filePath) + ["--"] + flags, environment: hostSettings, inputFiles: reading.inputs, outputFiles: [output])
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
