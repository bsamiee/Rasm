internal import Concurrency
internal import CryptoKit
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

private struct Inventory: Codable, Equatable {
    let sources: [String]
    let paths: [String: String]

    var identity: String { fingerprint([paths.sorted { left, right in left.key < right.key }.flatMap { name, path in [name, path] }]) }
}

private struct Checkpoint: Codable, Equatable, Sendable {
    let inventory: String
    let files: [String]
    let key: String
    let size: Int64
}

private struct Inputs: Sendable {
    let directory: FilePath
    let layout: String
    let paths: [String: FilePath]
    let files: [String: (version: Stat, digest: Data, contribution: Data)]
    private let aliases: [FilePath: [String]]

    init(_ names: Set<String>, in directory: FilePath, layout: String, inventory: Set<String> = [], reusing previous: Self? = nil) throws(any Error) {
        self.directory = directory
        self.layout = layout
        let resolved = try names.union(inventory).compactMap { name -> (String, FilePath)? in
            try CompilerError.checkCancellation()
            let file = directory.pushing(FilePath(name))
            return try (previous?.paths[name] ?? FileError.ifPresent(file.url) { try file.resolved() }).map { (name, $0) }
        }
        let links = Dictionary(grouping: resolved, by: \.1).mapValues { $0.map(\.0) }
        let observed = try links.filter { !names.isDisjoint(with: $0.value) }.flatMap { path, names in
            let known = names.lazy.compactMap { previous?.files[$0] }.first
            let content = try known.map { (version: $0.version, digest: $0.digest) } ?? path.content()
            let physical = path.relative(to: directory)
            return names.map { name in
                let part = previous?.files[name]?.contribution ?? (name == layout ? content.digest : Data(SHA256.hash(data: Data("\(name)\0\(physical)\0".utf8) + content.digest)))
                return (name, (version: content.version, digest: content.digest, contribution: part))
            }
        }
        paths = Dictionary(uniqueKeysWithValues: resolved)
        aliases = links
        files = Dictionary(uniqueKeysWithValues: observed)
    }

    func including(_ names: Set<String>) throws(CompilerError) -> Self {
        try CompilerError.catching { try names.allSatisfy { files[$0] != nil } ? self : Self(names.union(files.keys), in: directory, layout: layout, inventory: Set(paths.keys), reusing: self) }
    }

    func key(_ source: String, reading dependencies: [String]) -> String? {
        let names = [source] + dependencies
        let parts = names.compactMap { files[$0]?.contribution }
        return parts.count == names.count ? fingerprint([], parts) : nil
    }

    func compare(_ names: Set<String>) throws(any Error) {
        let changed = try names.filter { name in
            let known = try CompilerError.require(files[name], or: .modifiedInputs([name]))
            let path = try CompilerError.require(paths[name], or: .modifiedInputs([name]))
            return try FileError.ifPresent(directory.pushing(FilePath(name)).resolved) != path
                || (path.stat(followTargetSymlink: false).contentVersion != known.version && path.content().digest != known.digest)
        }
        try CompilerError.require(changed.isEmpty, .modifiedInputs(changed.sorted()))
    }

    func dependencies(
        of units: [String], using driver: Configuration, flags: [String], excluding roots: [FilePath], settings: [String], compiling output: FilePath? = nil
    ) async throws(CompilerError) -> [String: [String]] {
        let mode = output.map { ["-c", "-o", $0.string, "-MD", "-MF", "-"] } ?? ["-M", "-MG"]
        let report = try await driver.run(flags + mode + dependencyOptions + units, output: .bytes(limit: .max))
        let sources = Set(units)
        let physical = Dictionary(grouping: units) { paths[$0] }
        do throws(CompilerError) {
            return try CompilerError.catching {
                func resolved(_ file: FilePath) throws(CompilerError) -> (lookup: String, path: FilePath) {
                    let lookup = file.string == layout ? layout : file.relative(to: directory)
                    let absolute = directory.pushing(file)
                    return try CompilerError.catching { (lookup, try paths[lookup] ?? FileError.ifPresent(absolute.resolved) ?? absolute) }
                }
                let selections = try rules(report, for: units).map { names in
                    var failure: CompilerError { .invalidReport(units + names) }
                    let candidates = names.lazy.map { FilePath($0) }.filter { file in !file.isLexicallyNormal || !roots.contains(where: file.starts(with:)) || file.string == layout }
                    let included = try candidates.map(resolved)
                    let main = try CompilerError.require(included.first { sources.contains($0.lookup) || physical[$0.path] != nil }, or: failure)
                    let matches = sources.contains(main.lookup) ? [main.lookup] : physical[main.path] ?? []
                    try CompilerError.require(matches.count == 1, failure)
                    let headers = included.filter { $0.lookup != main.lookup && ($0.lookup == layout || !roots.contains(where: $0.path.starts(with:))) }
                    let linked = Set(headers.map(\.path)).flatMap { aliases[$0] ?? [] }
                    return (matches[0], Set(headers.map(\.lookup)).union(linked).union(settings).sorted())
                }
                return try Dictionary(selections) { _, _ in throw CompilerError.invalidReport(units) }
            }
        } catch .invalidReport where output == nil { return [:] }
    }

    func compile(
        _ source: String, to stage: URL, using driver: Configuration, flags: [String], excluding roots: [FilePath], settings: [String]
    ) async throws(CompilerError) -> (files: [String], key: String) {
        let output = try CompilerError.catching { try stage.localPath }
        func run(_ inputs: Self) async throws(CompilerError) -> [String] {
            let report = try await inputs.dependencies(of: [source], using: driver, flags: flags, excluding: roots, settings: settings, compiling: output)
            return try CompilerError.require(report[source], or: .invalidReport([source]))
        }
        let names = try await run(self)
        let active = Set(names).union([source])
        let current: Self
        let signature: String
        switch key(source, reading: names) {
        case let known?:
            current = self
            signature = known
        case nil:
            current = try including(active)
            signature = try CompilerError.require(current.key(source, reading: names), or: .modifiedInputs(active.subtracting(current.files.keys).sorted()))
            try CompilerError.catching { try output.unlink() }
            try CompilerError.require(try await run(current) == names, .modifiedInputs(names))
        }
        try CompilerError.catching { try current.compare(active) }
        return (names, signature)
    }
}

// --- [VALUES] --------------------------------------------------------------------------

private let dependencyTarget = "shader"
private let dependencyOptions = ["-MP", "-MT", dependencyTarget]

// --- [OPERATIONS] ----------------------------------------------------------------------

private func fingerprint(_ groups: [[String]], _ digests: [Data] = []) -> String {
    var hash = SHA256()
    groups.forEach { group in SHA256.hash(bytes: group.joined(separator: "\0").utf8Span.span.bytes).withBytes { hash.update(bytes: $0) } }
    digests.forEach { hash.update(bytes: $0.bytes) }
    return hash.finalize().withBytes { $0.hexEncodedString() }
}

extension CodableFile { fileprivate func cached() throws(FileError) -> Value? { do throws(FileError) { return try url.nonemptyFile == nil ? nil : read() } catch .decoding { return nil } } }

extension CodableFile where Value: Equatable { fileprivate func update(_ value: Value, from prior: Value?) throws(any Error) { try [value].filter { $0 != prior }.forEach { try write($0) } } }

extension FilePath {
    fileprivate consuming func relative(to directory: FilePath) -> String {
        _ = removePrefix(directory)
        return isEmpty ? "." : string
    }

    fileprivate func content() throws(FileError) -> (version: Stat, digest: Data) {
        let file = try FileError.catching(at: self) { try FileDescriptor.open(self, relativeTo: .workingDirectory, .readOnly, options: [.closeOnExec, .nonBlocking, .noFollow]) }
        return try FileError.withCleanup { () throws(FileError) in
            try FileError.catching(at: self) {
                let opened = try file.stat().contentVersion
                try Errno.require(opened.type == .regular, .invalidArgument)
                let block = max(1, opened.preferredIOBlockSize)
                var hash = SHA256()
                var offset: Int64 = 0
                while offset < opened.size, case let bytes = try file.readData(fromAbsoluteOffset: offset, length: min(block, Int(opened.size - offset))), !bytes.isEmpty {
                    try FileError.checkCancellation()
                    hash.update(bytes: bytes.bytes)
                    offset += Int64(bytes.count)
                }
                try Errno.require(offset == opened.size && stat(followTargetSymlink: false).contentVersion == opened, .resourceBusy)
                return (opened, Data(hash.finalize()))
            }
        } cleanup: { () throws(FileError) in
            try FileError.catching(at: self) { try file.close() }
        }
    }
}

extension URL {
    fileprivate var nonemptyFile: Stat? { get throws(FileError) { try status(followingLinks: false).flatMap { $0.type == .regular && $0.size > 0 ? $0 : nil } } }

    fileprivate func locked<T>(_ name: String, _ body: (URL) async throws(CompilerError) -> T) async throws(CompilerError) -> T {
        let lock = try await CompilerError.catching {
            try createDirectory()
            return try await OwnedFileDescriptor.openLocked(at: appending(component: name).localPath).relinquish()
        }
        return try await CompilerError.withCleanup { () async throws(CompilerError) in
            try CompilerError.checkCancellation()
            return try await withTemporaryDirectory(body)
        } cleanup: { () async throws(CompilerError) in
            try CompilerError.catching { try lock.close() }
        }
    }

    fileprivate func verified() throws(any Error) -> (version: Stat, digest: Data)? {
        let receipt = appendingPathExtension("sha256")
        let count = SHA256.Digest.byteCount
        switch try nonemptyFile {
        case .some where try receipt.nonemptyFile?.size == Int64(count):
            let value = try localPath.content()
            return try receipt.contents(maximumBytes: count) == value.digest ? value : nil
        default: return nil
        }
    }

    fileprivate func publish(_ stage: URL) throws(any Error) -> (version: Stat, digest: Data) {
        let value = try stage.localPath.content()
        try CompilerError.require(value.version.size > 0, .missingObject(stage.lastPathComponent))
        try CompilerError.checkCancellation()
        try stage.localPath.rename(to: localPath)
        try appendingPathExtension("sha256").writeAtomically(value.digest, durability: .atomic)
        return (try localPath.stat(followTargetSymlink: false).contentVersion, value.digest)
    }

    fileprivate func install(from source: URL, content: (version: Stat, digest: Data)) async throws(any Error) {
        func matches(_ url: URL) throws(any Error) -> Bool {
            switch try url.nonemptyFile {
            case let file? where file.size == content.version.size:
                let stream = try file.deviceID == content.version.deviceID ? url.resourceValues(forKeys: [.fileContentIdentifierKey]).fileContentIdentifier : nil
                let shared = try stream != nil && stream == source.resourceValues(forKeys: [.fileContentIdentifierKey]).fileContentIdentifier && source.nonemptyFile?.contentVersion == content.version
                return try shared ? url.nonemptyFile?.contentVersion == file.contentVersion : url.localPath.content().digest == content.digest
            default: return false
            }
        }
        try CompilerError.checkCancellation()
        let destination = try matches(self) ? nil : deletingLastPathComponent()
        try await destination?.withTemporaryDirectory { scratch async throws(CompilerError) in
            try await CompilerError.catching {
                var stage = scratch.appending(component: lastPathComponent)
                try await source.localPath.copy(to: stage.localPath, options: .clone)
                try CompilerError.require(try matches(stage), .missingObject(source.lastPathComponent))
                var attributes = URLResourceValues()
                attributes.contentModificationDate = .now
                try stage.setResourceValues(attributes)
                try CompilerError.checkCancellation()
                try stage.localPath.rename(to: localPath)
            }
        }
    }
}

private func rules(_ report: [UInt8], for sources: [String]) throws(CompilerError) -> [[String]] {
    var failure: CompilerError { .invalidReport(sources + [String(decoding: report, as: UTF8.self).debugDescription]) }
    let space = UInt8(ascii: " ")
    let slash = UInt8(ascii: "\\")
    func decoded(_ name: ArraySlice<UInt8>) throws(CompilerError) -> String {
        let path = try CompilerError.require(String(validating: name, as: UTF8.self), or: failure)
        return name.contains(slash) || name.contains(UInt8(ascii: "$"))
            ? path.replacing(/\\+[ #]?|\$\$/.matchingSemantics(.unicodeScalar)) { match in
                switch match.output.last {
                case " ": match.output.suffix(match.output.utf8.count / 2)
                case "#", "$": match.output.dropFirst()
                default: match.output
                }
            } : path
    }
    let marker = "\(dependencyTarget): ".utf8
    let lines = report.split(separator: UInt8(ascii: "\n")).map { $0.last == UInt8(ascii: "\r") ? $0.dropLast() : $0 }.filter { !$0.isEmpty }
    let starts = lines.indices.filter { lines[$0].starts(with: marker) }
    try CompilerError.require(starts.first == 0 && starts.count == sources.count, failure)
    return try zip(starts, starts.dropFirst() + [lines.endIndex]).map { start, end throws(CompilerError) in
        let block = lines[start..<end]
        let wrapped = block.dropFirst().prefix { $0.first == space }.count
        let fields = try block.prefix(wrapped + 1).enumerated().map { index, line throws(CompilerError) in
            let field = index == 0 ? line.dropFirst(marker.count) : line.drop { $0 == space }
            try CompilerError.require(index == wrapped || field.last == slash, failure)
            return index == wrapped ? field : field.dropLast()
        }
        let phony = try block.dropFirst(wrapped + 1).map { line throws(CompilerError) in
            try CompilerError.require(line.last == UInt8(ascii: ":") && line.count > 1, failure)
            return line.dropLast()
        }
        let rule = Array(fields.joined())
        let omitted = rule.count - phony.count - phony.lazy.map(\.count).reduce(0, +)
        try CompilerError.require(omitted > 0, failure)
        var remaining = rule[...]
        let suffix = phony.drop { name in
            let next = remaining.dropFirst(name.count)
            let matches = next.first == space && remaining.starts(with: name)
            remaining = matches ? next.dropFirst() : remaining
            return matches
        }
        let main = remaining.prefix(omitted)
        try CompilerError.require(([main] + Array(suffix)).joined(separator: [space]).elementsEqual(remaining), failure)
        return try [decoded(main)] + phony.map(decoded)
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct MetalCompiler {
    private static let search = ["-I", "-isystem", "-F", "-iquote", "-iframework", "-idirafter", "--embed-dir="]

    let directory: FilePath
    let configuration: [String]
    let textures: [String]
    let options: [String]
    private var settings: [String] { configuration + textures }

    static func main() async {
        do throws(CompilerError) {
            let groups = CommandLine.arguments.dropFirst().split(separator: "--", omittingEmptySubsequences: false).map(Array.init)
            try CompilerError.require(groups.count == 6 && groups[0].count >= 5 && !groups[2].isEmpty && !groups[3].isEmpty && !groups[5].isEmpty, .invalidArguments)
            try CompilerError.require(!groups.joined().contains("") && groups[1].allSatisfy { !search.contains($0) }, .invalidArguments)
            let command = groups[0]
            let directory = try CompilerError.catching { try FilePath(command[1]).resolved() }
            var roots: [FilePath: Bool] = [:]
            func portable(_ name: String) throws(CompilerError) -> String {
                let path = FilePath(name)
                let alias =
                    try path.isRelative || path.starts(with: directory)
                    ? nil
                    : CompilerError.catching {
                        try path.ancestors.first { ancestor in
                            let matches = try roots[ancestor] ?? (FileError.ifPresent(ancestor.resolved) == directory)
                            roots[ancestor] = matches
                            return matches
                        }
                    }
                return path.relative(to: alias ?? directory)
            }
            let options = try groups[1].map { option throws(CompilerError) in
                try search.first(where: option.hasPrefix).map { flag throws(CompilerError) in flag + (try portable(String(option.dropFirst(flag.count)))) } ?? option
            }
            let compiler = try Self(directory: directory, configuration: groups[2].map(portable), textures: groups[5].map(portable), options: options)
            let digest = (cmake: FilePath(command[4]), script: command[3], arguments: Array(command.dropFirst(5)))
            try await compiler.build(command[2], to: URL(filePath: command[0], directoryHint: .notDirectory), digest: digest, sources: groups[3].map(portable), headers: Set(groups[4].map(portable)))
        } catch {
            do { _ = try FileDescriptor.standardError.writeAll("error: \(error.reason)\n".utf8) } catch { exit(EX_IOERR) }
            let code =
                switch error {
                case .invalidArguments: EX_USAGE
                default: EXIT_FAILURE
                }
            exit(code)
        }
    }

    private func arguments(_ flags: [String], in scratch: URL, defaults: [String] = []) throws(any Error) -> [String] {
        let policy = directory.pushing(FilePath(configuration[0])).string
        switch (defaults, configuration.dropFirst()) {
        case ([], []): return ["--config", policy] + flags
        case (_, let overrides):
            let included = defaults + ["@" + policy] + flags + overrides.map { "@" + directory.pushing(FilePath($0)).string }
            let lines = included.map { argument in "\"" + argument.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\"" }
            let file = scratch.appending(component: UUID().uuidString).appendingPathExtension("cfg")
            try Data(lines.joined(separator: "\n").utf8).write(to: file, options: .withoutOverwriting)
            return ["--config", try file.localPath.string]
        }
    }

    private func build(_ target: String, to output: URL, digest: (cmake: FilePath, script: String, arguments: [String]), sources: [String], headers: Set<String>) async throws(CompilerError) {
        let environment = ProcessInfo.processInfo.environment
        let tools = try await Configuration.discover(in: directory, cmake: digest.cmake, environment: environment)
        let math = [
            (setting: "MTL_MATH_MODE", flag: "-fmetal-math-mode", values: ["RELAXED", "SAFE", "FAST"]),
            (setting: "MTL_MATH_FP32_FUNCTIONS", flag: "-fmetal-math-fp32-functions", values: ["PRECISE", "FAST"])
        ].compactMap { option in environment[option.setting].flatMap { value in option.values.contains(value) ? "\(option.flag)=\(value.lowercased())" : nil } }
        let configurationName = environment["CONFIGURATION"]
        let (lines, recording): (Bool, [String]) =
            switch (environment["MTL_ENABLE_DEBUG_INFO"], configurationName) {
            case ("INCLUDE_SOURCE", _), (nil, "Debug"): (true, ["-frecord-sources"])
            case ("YES", _): (true, [])
            default: (false, [])
            }
        func debug(_ root: String) -> [String] { lines ? ["-gline-tables-only", "-ffile-compilation-dir=/^checkout", "-ffile-prefix-map=\(root)=/^checkout/"] + recording : [] }
        let compression = configurationName == "Release" && !lines ? ["-mz=modules"] : []
        let overrides = math + (environment["MTL_OPTIMIZATION_LEVEL"] == "s" ? ["-Os"] : [])

        let key = fingerprint([tools.identity, configuration, options, overrides, debug("./"), textures, [target]])
        let userCache: String? = withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(PATH_MAX)) { path in
            let count = unsafe confstr(_CS_DARWIN_USER_CACHE_DIR, path.baseAddress, path.count)
            return (1...path.count).contains(count) ? unsafe path.baseAddress.flatMap { bytes in unsafe String(validatingCString: bytes) } : nil
        }
        let roots = [environment["METAL_AIR_CACHE_DIR"], userCache, environment["CCHROOT"], environment["XDG_CACHE_HOME"]]
        let base = roots.compactMap(\.self).first { !$0.isEmpty }.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? URL.cachesDirectory
        let store = try CompilerError.catching {
            let folder = base.appending(component: "metal-air", directoryHint: .isDirectory)
            try folder.createDirectory()
            return try folder.canonical()
        }
        let cache = store.appending(path: "libraries/\(key)", directoryHint: .isDirectory)
        try await cache.locked("Library.lock") { scratch async throws(CompilerError) in
            try await CompilerError.catching {
                let generated = scratch.appending(component: "layout.metal")
                let stamp = try generated.localPath.string
                let layout = ["-Dinterface_output:STRING=\(stamp)", "-Dinterface_content:STRING=[[visible]] void layout_@digest@() {}", "-P", digest.script]
                try await tools.cmake.run(digest.arguments + layout, output: .discarded)
                try CompilerError.require(try generated.nonemptyFile != nil, .missingObject(stamp))
                let order = sources + [stamp]
                try CompilerError.require(Set(order).count == order.count, .invalidArguments)

                let records = order.map { source in
                    let name = fingerprint([source == stamp ? [] : [source]])
                    return (source, CodableFile<Checkpoint>(cache.appending(component: name).appendingPathExtension("json"), durability: .atomic))
                }
                let manifest = CodableFile<Inventory>(cache.appending(component: "inventory.json"), durability: .atomic)
                let last = try manifest.cached()
                let prior = last?.identity
                let (required, listed) = (Set(order + settings), headers.union(sources))
                let removed = Set(last?.paths.keys.filter { !listed.contains($0) } ?? [])
                let previous = try Dictionary(
                    uniqueKeysWithValues: records.compactMap { source, file in
                        try file.cached().flatMap { unit in unit.inventory == prior && removed.isDisjoint(with: unit.files) ? (source, unit) : nil }
                    })
                let active = required.union(previous.values.lazy.flatMap(\.files))
                let initial = try Inputs(active, in: directory, layout: stamp, inventory: listed)
                let paths = Dictionary(uniqueKeysWithValues: listed.map { ($0, initial.paths[$0]?.relative(to: directory) ?? "") })
                let currentInventory = Inventory(sources: sources, paths: paths)
                let inventory = currentInventory.identity
                let discover = paths.contains { name, path in last?.paths[name] != path }
                try CompilerError.require(required.isSubset(of: initial.files.keys), .modifiedInputs(required.subtracting(initial.files.keys).sorted()))

                @Sendable func air(_ key: String) -> URL { cache.appending(component: key).appendingPathExtension("air") }
                let name = output.lastPathComponent
                func library(_ units: [Checkpoint]) -> URL {
                    let key = fingerprint([compression, [name], units.map(\.key)])
                    return cache.appending(component: key).appendingPathExtension("metallib")
                }
                func cached(_ source: String, reading files: [String], in inputs: Inputs) throws(any Error) -> Checkpoint? {
                    try inputs.key(source, reading: files).flatMap { key in
                        let prior = previous[source]
                        let size = prior?.key == key ? prior?.size : nil
                        return try air(key).nonemptyFile.flatMap { file in size == nil || size == file.size ? Checkpoint(inventory: inventory, files: files, key: key, size: file.size) : nil }
                    }
                }
                let available = try previous.compactMapKeyedValues { source, prior in try cached(source, reading: prior.files, in: initial) }
                let ready = order.compactMap { available[$0] }
                try CompilerError.checkCancellation()
                let complete = last == currentInventory && Set(ready.map(\.key)).count == order.count && available == previous ? library(ready) : nil
                let built: (URL, (version: Stat, digest: Data))
                switch (complete, try complete?.verified()) {
                case (let result?, let hit?):
                    try initial.compare(active)
                    built = (result, hit)
                default:
                    let candidates = try available.filter { try air($0.value.key).verified() != nil }

                    let scan = sources.filter { source in
                        switch (previous[source], candidates[source]) {
                        case (let prior?, let candidate?): discover || prior.key != candidate.key
                        case (let prior?, nil): prior.files.contains { initial.files[$0] == nil }
                        default: false
                        }
                    }
                    let ordinary = !scan.isEmpty || sources.contains { candidates[$0] == nil }
                    let observed = try ordinary ? initial.including(headers) : initial
                    let identity = tools.identity + [tools.sdk.string, tools.resources.string, try store.localPath.string]
                    let module = try await ordinary ? textureModule(in: store, metal: tools.metal, identity: identity, overrides: overrides, inputs: observed) : []
                    let excluded = try [tools.sdk, tools.resources, store.appending(component: "pcm").localPath, scratch.localPath]
                    let flags = try arguments(options, in: scratch) + overrides
                    let compile = flags + debug(directory.string + "/")
                    let scanFlags = compile + module
                    let scanned = try await scan.isEmpty ? [:] : observed.dependencies(of: scan, using: tools.metal, flags: scanFlags, excluding: excluded, settings: settings)
                    let inputs = try observed.including(Set(scanned.values.joined()))
                    let confirmed = try scanned.compactMapKeyedValues { source, files in
                        switch candidates[source] {
                        case let hit? where hit.files == files: return hit
                        default: return try cached(source, reading: files, in: inputs).flatMap { unit in try air(unit.key).verified() == nil ? nil : unit }
                        }
                    }
                    let pending = Set(scan)
                    let products = candidates.filter { !pending.contains($0.key) }.merging(confirmed) { _, scanned in scanned }
                    try CompilerError.checkCancellation()
                    try manifest.update(currentInventory, from: last)
                    let metal = tools.metal
                    let requiredSettings = settings
                    let units = try await order.concurrentMap(reusing: { products[$0] }) { source async throws(CompilerError) in
                        try CompilerError.checkCancellation()
                        let stage = scratch.appending(component: UUID().uuidString).appendingPathExtension("air")
                        let flags = source == stamp ? compile : scanFlags
                        let (files, key) = try await inputs.compile(source, to: stage, using: metal, flags: flags, excluding: excluded, settings: requiredSettings)
                        return try CompilerError.catching {
                            try CompilerError.require(try stage.nonemptyFile != nil, .missingObject(source))
                            let destination = air(key)
                            let object = try destination.verified() ?? destination.publish(stage)
                            return Checkpoint(inventory: inventory, files: files, key: key, size: object.version.size)
                        }
                    }
                    var keys = Set<String>()
                    try zip(records, units).forEach { record, unit in
                        let (source, file) = record
                        let size = try air(unit.key).nonemptyFile?.size
                        try CompilerError.require(size == unit.size && keys.insert(unit.key).inserted, .missingObject(source))
                        try file.update(unit, from: previous[source])
                    }
                    try CompilerError.checkCancellation()
                    try order.dropFirst(units.count).first.map(CompilerError.missingObject)?.raise()
                    let result = library(units)
                    let stage = scratch.appending(component: name)
                    func verifyInputs() throws(any Error) {
                        let current = try Inputs(required.union(units.lazy.flatMap(\.files)), in: directory, layout: stamp)
                        let changed = zip(order, units).compactMap { source, unit in current.key(source, reading: unit.files) == unit.key ? nil : source }
                        try CompilerError.require(changed.isEmpty, .modifiedInputs(changed))
                    }
                    let content: (version: Stat, digest: Data)
                    switch try result == complete ? nil : result.verified() {
                    case let hit?:
                        try verifyInputs()
                        content = hit
                    case nil:
                        let link = try compression.isEmpty ? flags : arguments(options, in: scratch, defaults: compression) + overrides
                        let objects = try units.map { try air($0.key).localPath.string }
                        try await tools.metal.run(link + recording + objects + ["-o", try stage.localPath.string], output: .discarded)
                        try verifyInputs()
                        content = try result.publish(stage)
                    }
                    built = (result, content)
                }
                try await output.install(from: built.0, content: built.1)
            }
        }
    }

    private func textureModule(in store: URL, metal: Configuration, identity: [String], overrides: [String], inputs: Inputs) async throws(CompilerError) -> [String] {
        let root = FilePath(textures[0]).removingLastComponent()
        let names = try textures.map { source throws(CompilerError) in
            var path = FilePath(source)
            try CompilerError.require(path.removePrefix(root) && !path.isEmpty && path.components.allSatisfy { $0.kind == .regular }, .invalidArguments)
            return path.string
        }
        try CompilerError.require(Set(names).count == names.count, .invalidArguments)
        let digests = try settings.map { name throws(CompilerError) in try CompilerError.require(inputs.files[name]?.digest, or: .modifiedInputs([name])) }
        let flags = options.filter { !Self.search.contains(where: $0.hasPrefix) }
        func modules(in directory: String) -> [String] { ["-fmodules-validate-input-files-content", "-fmodules-cache-path=\(directory)"] }
        let emit = ["-Xclang", "-module-file-deps", "-Xclang", "-emit-module", "-Xclang", "-fmodule-name=textures", "-x", "metal", "-c", "-MD", "-MF", "-"] + dependencyOptions
        let key = fingerprint([identity, configuration, flags, overrides, modules(in: "Modules"), emit, names], digests)
        let folder = store.appending(path: "pcm/\(key)", directoryHint: .isDirectory)
        let module = folder.appending(component: "textures.pcm")
        let modulePath = module.path(percentEncoded: false)
        let load = modules(in: folder.appending(component: "Modules").path(percentEncoded: false))
        return try await folder.locked("module.lock") { scratch async throws(CompilerError) in
            try await CompilerError.catching {
                try inputs.compare(Set(settings))
                let manifest = CodableFile<[String: Data]>(module.appendingPathExtension("json"), durability: .atomic)
                let copies = names.map { folder.appending(path: $0) }
                let paths = copies.map { $0.path(percentEncoded: false) }
                let supplied = Dictionary(uniqueKeysWithValues: zip(paths, digests.suffix(textures.count)))
                func matches(_ files: [String: Data]) throws(any Error) -> Bool {
                    try files.allSatisfy { path, expected in
                        let file = directory.pushing(FilePath(path))
                        return try file.status(followingLinks: false)?.type == .regular && file.content().digest == expected
                    }
                }
                let imported = load + ["-Xclang", "-fmodule-file=\(modulePath)"]
                switch try manifest.cached() {
                case let files? where try files[modulePath] != nil && matches(supplied) && matches(files): return imported
                default:
                    let staged = try zip(textures, copies).map { source, copy in
                        let bytes = try directory.pushing(FilePath(source)).url.contents(maximumBytes: .max)
                        let data = try CompilerError.require(bytes, or: .modifiedInputs([source]))
                        try CompilerError.require(Data(SHA256.hash(data: data)) == inputs.files[source]?.digest, .modifiedInputs([source]))
                        try copy.writeAtomically(data, durability: .atomic)
                        return try copy.localPath.string
                    }
                    let stage = scratch.appending(component: module.lastPathComponent)
                    let output = try stage.localPath.string
                    let command = try arguments(flags, in: scratch) + overrides + load + emit + [staged[0], "-o", output]
                    let report = try await metal.run(command, output: .bytes(limit: .max))
                    let prerequisites = try rules(report, for: [staged[0]])[0]
                    try CompilerError.require(prerequisites.contains(staged[0]), .invalidReport(prerequisites))
                    let loaded = Set(prerequisites.filter { $0 != output && FilePath($0).extension == "pcm" })
                    let recorded = try loaded.map { path in (path, try directory.pushing(FilePath(path)).content().digest) }
                    try inputs.compare(Set(settings))
                    try CompilerError.require(try matches(supplied), .modifiedInputs(paths))
                    let signature = try stage.localPath.content()
                    try CompilerError.require(signature.version.size > 0, .missingObject(output))
                    try CompilerError.checkCancellation()
                    try stage.localPath.rename(to: module.localPath)
                    let imports = Dictionary(uniqueKeysWithValues: recorded).merging([modulePath: signature.digest]) { _, current in current }
                    try manifest.write(imports)
                    return imported
                }
            }
        }
    }
}
