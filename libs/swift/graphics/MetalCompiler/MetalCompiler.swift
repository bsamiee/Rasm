internal import AsyncAlgorithms
internal import Concurrency
internal import CryptoKit
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

private struct Library: Codable, Equatable, Sendable {
    let inventory: Set<String>
    let dependencies: [String: Set<String>]
}

private struct Input: Equatable, Sendable {
    let path: String
    let digest: Data
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func fingerprint(_ parts: [Data]) -> String { SHA256.hash(data: Data(parts.flatMap { SHA256.hash(data: $0) })).hexEncodedString() }

extension JSONFile {
    fileprivate func cached() throws(FileError) -> Value? { do throws(FileError) { return try url.status(followingLinks: false)?.type == .regular ? read() : nil } catch .decoding { return nil } }
}

extension FilePath {
    fileprivate consuming func relative(to directory: FilePath) -> String {
        _ = removePrefix(directory)
        return isEmpty ? "." : string
    }
}

extension URL {
    fileprivate func regularBytes() throws(FileError) -> Data? {
        try status(followingLinks: false)?.type == .regular ? FileError.ifPresent(self) { try Data(contentsOf: self, options: .mappedIfSafe) } : nil
    }

    fileprivate func replace(with bytes: Data) throws(CompilerError) {
        try CompilerError.catching {
            let replacement = try regularBytes() == bytes ? nil : bytes
            try CompilerError.checkCancellation()
            try replacement?.write(to: self, options: .atomic)
        }
    }

    fileprivate func locked(_ name: String, _ body: () async throws(any Error) -> Void) async throws(CompilerError) {
        try await CompilerError.catching {
            try createDirectory()
            let lock = try await OwnedFileDescriptor.openLocked(at: appending(component: name).localPath)
            try CompilerError.checkCancellation()
            try await body()
            try lock.close()
        }
    }

    fileprivate func publish<Value: Sendable>(_ suffix: String, _ produce: (URL) async throws(any Error) -> (URL, Value)) async throws(CompilerError) -> (file: URL, value: Value) {
        try await CompilerError.catching {
            let stage = appending(component: UUID().uuidString).appendingPathExtension(suffix)
            defer { try? stage.localPath.unlink() }
            let (destination, value) = try await produce(stage)
            try CompilerError.require(try stage.status(followingLinks: false)?.type == .regular, .missingObject(stage.lastPathComponent))
            try CompilerError.checkCancellation()
            try stage.localPath.rename(to: destination.localPath)
            return (destination, value)
        }
    }
}

private func rules(in report: String, target: String, expecting sources: [String]) throws(CompilerError) -> [(omitted: String, inputs: [String])] {
    func decoded(_ path: Substring, quotingTabs: Bool = false) -> String {
        String(
            path.replacing(/(\\*)\\([ \t])|\\#|\$\$/) { match -> String in
                switch match.output.2 {
                case "\t" where !quotingTabs: String(match.output.0)
                case let separator?: String(repeating: "\\", count: (match.output.1?.count ?? 0) / 2) + separator
                case nil: match.output.0 == "$$" ? "$" : "#"
                }
            })
    }
    let lines = report.replacing("\\\r\n", with: " ").replacing("\\\n", with: " ").split(whereSeparator: \.isNewline)
    let headers = lines.indices.filter { lines[$0].contains(": ") }
    var failure: CompilerError { .invalidReport(sources + ["expected \(target) with one omitted phony target per rule", report.debugDescription]) }
    try CompilerError.require(headers.first == 0 && headers.count == sources.count, failure)
    return try zip(headers, headers.dropFirst() + [lines.endIndex]).map { start, end throws(CompilerError) in
        let line = lines[start]
        let divider = try CompilerError.require(line.firstRange(of: ": "), or: failure)
        try CompilerError.require(decoded(line[..<divider.lowerBound], quotingTabs: true) == target, failure)
        let names = line[divider.upperBound...].matches(of: /(?:\\ |[^ ])+/).map { decoded($0.output) }
        let phony = try lines[(start + 1)..<end].map { rule throws(CompilerError) in
            try CompilerError.require(rule.last == ":", failure)
            return decoded(rule.dropLast())
        }
        let dependencies = Set(phony)
        let inputs = Set(names)
        let omitted = inputs.subtracting(dependencies)
        try CompilerError.require(inputs.count == names.count && dependencies.count == phony.count && dependencies.isSubset(of: inputs) && omitted.count == 1, failure)
        return (try CompilerError.require(omitted.first, or: failure), names)
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalCompiler {
    let directory: FilePath
    let configuration: [String]
    let textures: [String]

    static func main() async {
        do throws(CompilerError) {
            let groups = CommandLine.arguments.dropFirst().split(separator: "--", omittingEmptySubsequences: false).map(Array.init)
            let search = ["-I", "-isystem", "-F"]
            try CompilerError.require(groups.count == 6 && groups[0].count >= 5 && !groups[2].isEmpty && !groups[3].isEmpty && !groups[5].isEmpty, .invalidArguments)
            try CompilerError.require(!groups.joined().contains("") && groups[1].allSatisfy { !search.contains($0) }, .invalidArguments)
            let command = groups[0]
            let directory = try CompilerError.catching { try FilePath(command[1]).url.canonical().localPath }
            func portable(_ name: String) throws(CompilerError) -> String {
                let path = FilePath(name)
                let alias =
                    try path.isRelative || path.starts(with: directory)
                    ? nil : CompilerError.catching { try path.ancestors.first { ancestor in try FileError.ifPresent(ancestor.url) { try ancestor.url.canonical().localPath } == directory } }
                return path.relative(to: alias ?? directory)
            }
            let options = try groups[1].map { option throws(CompilerError) in
                try search.first(where: option.hasPrefix).map { flag throws(CompilerError) in flag + (try portable(String(option.dropFirst(flag.count)))) } ?? option
            }
            let compiler = try Self(directory: directory, configuration: groups[2].map(portable), textures: groups[5].map(portable))
            let digest = (cmake: FilePath(command[4]), script: command[3], arguments: Array(command.dropFirst(5)))
            try await compiler.build(
                command[2], to: URL(filePath: command[0], directoryHint: .notDirectory), digest: digest, options: options, sources: groups[3].map(portable), headers: Set(groups[4].map(portable)))
        } catch {
            _ = try? FileDescriptor.standardError.writeAll("error: \(error.reason)\n".utf8)
            let code =
                switch error {
                case .invalidArguments: EX_USAGE
                default: EXIT_FAILURE
                }
            exit(code)
        }
    }

    private func build(
        _ target: String, to output: URL, digest: (cmake: FilePath, script: String, arguments: [String]), options: [String], sources: [String], headers: Set<String>
    ) async throws(CompilerError) {
        let environment = ProcessInfo.processInfo.environment
        let tools = try await Configuration.discover(in: directory, cmake: digest.cmake, environment: environment)
        let math = [
            (setting: "MTL_MATH_MODE", flag: "-fmetal-math-mode", values: ["RELAXED", "SAFE", "FAST"]),
            (setting: "MTL_MATH_FP32_FUNCTIONS", flag: "-fmetal-math-fp32-functions", values: ["PRECISE", "FAST"])
        ].compactMap { option in environment[option.setting].flatMap { value in option.values.contains(value) ? "\(option.flag)=\(value.lowercased())" : nil } }
        let level = environment["MTL_ENABLE_DEBUG_INFO"]
        let record = level.map { $0 == "INCLUDE_SOURCE" } ?? (environment["CONFIGURATION"] == "Debug")
        let recording = record ? ["-frecord-sources"] : []
        func debug(_ root: String) -> [String] { record || level == "YES" ? ["-gline-tables-only", "-fdebug-prefix-map=\(root)=/^checkout/"] + recording : [] }
        let policy = ["--config", configuration[0]]
        let overrides = configuration.dropFirst().map { "@\($0)" } + math + (environment["MTL_OPTIMIZATION_LEVEL"] == "s" ? ["-Os"] : [])
        let compile = policy + options + overrides
        let link = policy + options + recording
        let settings = configuration + textures
        let groups = [tools.identity, compile + debug("./"), link, settings, [target]]
        let key = fingerprint(groups.map { Data($0.joined(separator: "\0").utf8) })

        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = unsafe confstr(_CS_DARWIN_USER_CACHE_DIR, &path, Int(PATH_MAX))
        let userCache = (1...path.count).contains(count) ? String(validating: path.prefix(count - 1), as: UTF8.self) : nil
        let roots = [environment["METAL_AIR_CACHE_DIR"], userCache, environment["CCHROOT"], environment["XDG_CACHE_HOME"]]
        let base = roots.compactMap(\.self).first { !$0.isEmpty }.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? URL.cachesDirectory
        let store = try CompilerError.catching {
            let folder = base.appending(component: "metal-air", directoryHint: .isDirectory)
            try folder.createDirectory()
            return try folder.canonical()
        }
        let cache = store.appending(path: "libraries/\(key)", directoryHint: .isDirectory)
        try await cache.locked("Library.lock") {
            let stamp = cache.appending(component: "layout.metal").path(percentEncoded: false)
            let layout = ["-Dinterface_output:STRING=\(stamp)", "-Dinterface_content:STRING=[[visible]] void layout_@digest@() {}", "-P", digest.script]
            try await tools.cmake.run(digest.arguments + layout, output: .discarded)

            // --- [DEPENDENCIES]

            let manifest = JSONFile<Library>(cache.appending(component: "Library.json"), durability: .atomic)
            let previous = try manifest.cached() ?? Library(inventory: [], dependencies: [:])
            let order = sources + [stamp]
            let inventory = headers.union(sources)
            let added = inventory.subtracting(previous.inventory)
            let removed = previous.inventory.subtracting(inventory)
            let requested = Set(order)
            try CompilerError.require(requested.count == order.count, .invalidArguments)
            let known = previous.dependencies.filter { requested.contains($0.key) }
            let reusable = known.filter { source, files in (source == stamp || added.isEmpty) && files.isDisjoint(with: removed) }
            let scan = sources.filter { known[$0] != nil && reusable[$0] == nil }
            let required = requested.union(settings)
            let prior = Set(known.values.joined()).subtracting(removed)
            var inputs: [String: Input] = [:]
            var links: [String: [String]] = [:]
            func observe(_ names: Set<String>) throws(CompilerError) {
                let files = try snapshot(names.subtracting(inputs.keys))
                files.filter { $0.key != $0.value.path }.forEach { name, file in links[file.path, default: []].append(name) }
                inputs.merge(files) { first, _ in first }
            }
            try observe(required.union(prior).union(added))
            try CompilerError.require(required.isSubset(of: inputs.keys), .modifiedInputs(required.subtracting(inputs.keys).sorted()))

            func object(_ source: String, reading dependencies: Set<String>) -> URL? {
                let names = [source] + dependencies.union(settings).sorted()
                let parts = names.compactMap { name in inputs[name].map { Data("\(name)\0\($0.path)\0".utf8) + $0.digest } }
                return names.count == parts.count ? cache.appending(component: fingerprint(parts)).appendingPathExtension("air") : nil
            }
            func cached(_ source: String, _ files: Set<String>) throws(FileError) -> (file: URL, value: Set<String>)? {
                try object(source, reading: files).flatMap { file throws(FileError) in try file.status(followingLinks: false)?.type == .regular ? (file, files) : nil }
            }
            var products = try reusable.compactMapKeyedValues(cached)
            let ordinary = sources.contains { products[$0] == nil }
            let moduleOptions = policy + options.filter { $0.hasPrefix("-D") } + overrides
            let module = try await ordinary ? textureModule(in: store, metal: tools.metal, identity: tools.identity, flags: moduleOptions, inputs: inputs) : []
            let excluded = try [tools.sdk.url, tools.resources.url, store.appending(component: "pcm")].compactMap { root in try FileError.ifPresent(root) { try root.canonical().localPath } }
            let arguments = compile + debug(directory.string + "/")
            let dependencyOptions = ["-MP", "-MT", "shader"]

            func dependencies(_ report: String, for units: [String]) throws(CompilerError) -> [String: Set<String>] {
                let entries = try rules(in: report, target: "shader", expecting: units)
                return try CompilerError.catching {
                    let selections = try entries.map { entry in
                        let ordered = try entry.inputs.compactMap { name -> (lookup: String, physical: String)? in
                            let lookup = FilePath(name).relative(to: directory)
                            let file = directory.pushing(FilePath(lookup))
                            let path = try inputs[lookup].map { directory.pushing(FilePath($0.path)) } ?? FileError.ifPresent(file.url) { try file.url.canonical().localPath } ?? file
                            return excluded.contains(where: path.starts(with:)) ? nil : (lookup, path.relative(to: directory))
                        }
                        let omitted = FilePath(entry.omitted).relative(to: directory)
                        let unitsAndHeaders = ordered.lazy.filter { !settings.contains($0.lookup) }
                        let source = unitsAndHeaders.first { $0.lookup == omitted } ?? unitsAndHeaders.first
                        var failure: CompilerError { .invalidReport(units + ["omitted \(omitted)", "selected \(source?.lookup ?? "no source")", report.debugDescription]) }
                        let main = try CompilerError.require(source, or: failure)
                        let matches = units.contains(main.lookup) ? [main.lookup] : units.filter { inputs[$0]?.path == main.physical }
                        try CompilerError.require(matches.count == 1, failure)
                        let files = ordered.filter { $0.lookup != main.lookup }.flatMap { file in [file.lookup] + (links[file.lookup] ?? []) }
                        return (matches[0], Set(files))
                    }
                    try CompilerError.require(Set(selections.map(\.0)).count == units.count, .invalidReport(units + ["duplicate source", report.debugDescription]))
                    return Dictionary(uniqueKeysWithValues: selections)
                }
            }
            switch scan {
            case []: break
            default:
                let report = try await tools.metal.run(arguments + module + ["-M", "-MG"] + dependencyOptions + scan, output: .string(limit: .max))
                switch Result(catching: { () throws(CompilerError) in try dependencies(report, for: scan) }) {
                case .failure(.invalidReport): break
                case .failure(let error): throw error
                case .success(let scanned):
                    try observe(Set(scanned.values.joined()))
                    try products.merge(scanned.compactMapKeyedValues(cached)) { _, current in current }
                }
            }
            var state: Library { Library(inventory: inventory, dependencies: products.mapValues(\.value)) }
            let missing = order.filter { products[$0] == nil }
            try observe(missing.contains { $0 != stamp } ? headers : [])

            // --- [CHECKPOINTS]

            try await missing.async.forEach { source async throws(CompilerError) in
                let flags = source == stamp ? arguments : arguments + module
                products[source] = try await cache.publish("air") { stage in
                    let command = flags + ["-c", source, "-o", try stage.localPath.string, "-MD", "-MF", "-"] + dependencyOptions
                    func compileUnit() async throws(CompilerError) -> Set<String> {
                        let report = try await tools.metal.run(command, output: .string(limit: .max))
                        return try CompilerError.require(dependencies(report, for: [source])[source], or: .invalidReport([source]))
                    }
                    let files = try await compileUnit()
                    let active = files.union(settings).union([source])
                    let discovered = active.subtracting(inputs.keys)
                    switch discovered.sorted() {
                    case []: break
                    case let names:
                        try stage.localPath.unlink()
                        try observe(discovered)
                        try CompilerError.require(try await compileUnit() == files, .modifiedInputs(names))
                    }
                    try compare(active, with: inputs)
                    let destination = try CompilerError.require(object(source, reading: files), or: .missingObject(source))
                    return (destination, files)
                }
                try CompilerError.catching { try manifest.write(state) }
            }

            // --- [PUBLICATION]

            try CompilerError.checkCancellation()
            let objects = try order.map { source in
                let file = try CompilerError.require(products[source]?.file, or: .missingObject(source))
                try CompilerError.require(try file.status(followingLinks: false)?.type == .regular, .missingObject(source))
                return file
            }
            let artifact = cache.appending(component: fingerprint(objects.map { Data($0.lastPathComponent.utf8) })).appendingPathExtension("metallib")
            let receipt = artifact.appendingPathExtension("sha256")
            let active = required.union(products.values.lazy.flatMap(\.value))
            let data: Data
            switch (try artifact.regularBytes(), try receipt.regularBytes()) {
            case (let cached?, let digest?) where Data(SHA256.hash(data: cached)) == digest:
                switch (scan, missing) {
                case ([], []): break
                default: try compare(active, with: inputs)
                }
                data = cached
            default:
                let linked = try await cache.publish("metallib") { stage in
                    try await tools.metal.run(link + objects.map { try $0.localPath.string } + ["-o", try stage.localPath.string], output: .discarded)
                    try compare(active, with: inputs)
                    return (artifact, try CompilerError.require(try stage.regularBytes(), or: .missingObject(stage.lastPathComponent)))
                }
                data = linked.value
                try receipt.replace(with: Data(SHA256.hash(data: data)))
            }
            try CompilerError.checkCancellation()
            switch missing {
            case [] where previous != state: try manifest.write(state)
            default: break
            }
            try output.deletingLastPathComponent().createDirectory()
            try output.replace(with: data)
        }
    }

    // --- [INPUTS]

    private func snapshot(_ names: Set<String>) throws(CompilerError) -> [String: Input] {
        try CompilerError.catching {
            let paths = try names.compactMap { name in
                let file = directory.pushing(FilePath(name)).url
                return try FileError.ifPresent(file) { (name, try file.canonical().localPath) }
            }
            let grouped = Dictionary(grouping: paths, by: \.1)
            let records = try grouped.flatMap { file, names in
                let bytes = try FileError.catching(at: file) { try Data(contentsOf: file.url, options: .mappedIfSafe) }
                let input = Input(path: file.relative(to: directory), digest: Data(SHA256.hash(data: bytes)))
                return names.map { name, _ in (name, input) }
            }
            return Dictionary(uniqueKeysWithValues: records)
        }
    }

    private func compare(_ names: Set<String>, with inputs: [String: Input]) throws(CompilerError) {
        let observed = try snapshot(names)
        let changed = names.filter { name in observed[name] == nil || observed[name] != inputs[name] }
        try CompilerError.require(changed.isEmpty, .modifiedInputs(changed.sorted()))
    }

    // --- [TEXTURES]

    private func textureModule(in store: URL, metal: Configuration, identity: [String], flags: [String], inputs: [String: Input]) async throws(CompilerError) -> [String] {
        let root = FilePath(textures[0]).removingLastComponent()
        let names = try textures.map { source throws(CompilerError) in
            var path = FilePath(source)
            try CompilerError.require(path.removePrefix(root) && !path.isEmpty && path.components.allSatisfy { $0.kind == .regular }, .invalidArguments)
            return path.string
        }
        try CompilerError.require(Set(names).count == names.count, .invalidArguments)
        let settings = configuration + textures
        let digests = try settings.map { name throws(CompilerError) in try CompilerError.require(inputs[name]?.digest, or: .modifiedInputs([name])) }
        func modules(in directory: String) -> [String] { ["-fmodules-validate-input-files-content", "-fmodules-cache-path=\(directory)"] }
        let emit = ["-Xclang", "-module-file-deps", "-Xclang", "-emit-module", "-Xclang", "-fmodule-name=textures", "-x", "metal", "-c", "-MD", "-MP", "-MF", "-"]
        let recipe = [store.path(percentEncoded: false)] + flags + modules(in: "Modules") + emit + names
        let key = fingerprint((identity + recipe).map { Data($0.utf8) } + digests)
        let folder = store.appending(path: "pcm/\(key)", directoryHint: .isDirectory)
        let module = folder.appending(component: "textures.pcm")
        let modulePath = module.path(percentEncoded: false)
        let options = modules(in: folder.appending(component: "Modules").path(percentEncoded: false))
        try await folder.locked("module.lock") {
            try compare(Set(settings), with: inputs)
            let manifest = JSONFile<[String: Data]>(module.appendingPathExtension("json"), durability: .atomic)
            let copies = names.map { folder.appending(path: $0) }
            let paths = copies.map { $0.path(percentEncoded: false) }
            let copied = Dictionary(uniqueKeysWithValues: zip(paths, digests.suffix(textures.count)))
            func matches(_ files: [String: Data]) throws(any Error) -> Bool {
                try files.allSatisfy { path, digest in try directory.pushing(FilePath(path)).url.regularBytes().map { Data(SHA256.hash(data: $0)) } == digest }
            }
            switch try manifest.cached() {
            case let files? where try files[modulePath] != nil && matches(files) && matches(copied): break
            default:
                _ = try FileError.ifPresent(manifest.url) { try manifest.url.localPath.unlink() }
                try Set(copies.map { $0.deletingLastPathComponent() }).forEach { try $0.createDirectory() }
                try zip(textures, copies).forEach { source, copy in
                    let bytes = try Data(contentsOf: directory.pushing(FilePath(source)).url)
                    try CompilerError.require(Data(SHA256.hash(data: bytes)) == inputs[source]?.digest, .modifiedInputs([source]))
                    try copy.replace(with: bytes)
                }
                let imports = try await folder.publish("pcm") { stage in
                    let output = try stage.localPath.string
                    let report = try await metal.run(flags + options + emit + [paths[0], "-o", output], output: .string(limit: .max))
                    let entry = try rules(in: report, target: output, expecting: [paths[0]])[0]
                    let prerequisites = entry.inputs
                    try CompilerError.require(prerequisites.contains(paths[0]), .invalidReport([paths[0], report.debugDescription]))
                    let loaded = Set(prerequisites.filter { $0 != output && FilePath($0).extension == "pcm" })
                    let observed = try snapshot(loaded)
                    try CompilerError.require(loaded.isSubset(of: observed.keys), .modifiedInputs(loaded.subtracting(observed.keys).sorted()))
                    try compare(Set(settings), with: inputs)
                    try CompilerError.require(try matches(copied), .modifiedInputs(paths))
                    let bytes = try CompilerError.require(try stage.regularBytes(), or: .missingObject(output))
                    let recorded = observed.mapValues(\.digest).merging([modulePath: Data(SHA256.hash(data: bytes))]) { _, digest in digest }
                    return (module, recorded)
                }
                try manifest.write(imports.value)
            }
            try compare(Set(settings), with: inputs)
            try CompilerError.checkCancellation()
        }
        return options + ["-Xclang", "-fmodule-file=\(modulePath)"]
    }
}
