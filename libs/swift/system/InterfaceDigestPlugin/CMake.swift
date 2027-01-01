internal import Foundation
internal import PackagePlugin

// --- [TYPES] ---------------------------------------------------------------------------

private enum Argument: Hashable {
    case value(String)
    case unresolved(String)
    case headers

    var text: String? {
        switch self {
        case .value(let string): string
        case .unresolved, .headers: nil
        }
    }

    var elements: [Self] {
        var depth = 0
        var previous: Unicode.Scalar?
        return switch self {
        case .value(let value) where value.isEmpty: []
        case .value(let value) where value.contains(";"):
            value.unicodeScalars.split { scalar in
                defer { previous = scalar }
                depth += scalar == "[" ? 1 : scalar == "]" ? -1 : 0
                return scalar == ";" && depth == 0 && previous != "\\"
            }.map { .value(String($0).replacing("\\;", with: ";")) }
        default: [self]
        }
    }

    static func joined(_ values: some Collection<Argument>) -> Self { values.first { $0.text == nil } ?? .value(values.compactMap(\.text).joined(separator: ";")) }
}

struct CMake {
    private enum Property: Hashable {
        case shared, local, files, bases, recursive, unresolved
        case headers(Argument, set: Argument = .value("HEADERS"))
        case components(Argument)
        case links(Argument)
    }

    private nonisolated(unsafe) static let token = #/(?s)#?\[(?<equals>=*)\[(?:\r?\n)?(?<bracket>.*?)\]\k<equals>\]|#[^\r\n]*|"(?<quoted>(?:\\.|[^"\\])*)"|[()]|(?:\\(?:\r\n|.)|[^\s#()"\\])+/#
    private nonisolated(unsafe) static let substitution = #/(?s)\\(\r?\n|.)|\$\{([^{}]+)\}|\$(?:<|(?:CACHE|ENV)\{)/#
    private nonisolated(unsafe) static let exclusion = #/ *exclude header [^"]*"([^"]+)"/#

    private let directory: URL
    private let properties: [Property: [Argument]]
    let project: String?

    init(directory: URL, includeRoot: URL, source: String, sourceRoot: URL) {
        self.directory = directory
        let root = Argument.value(directory.filePath)
        var symbols: [String: Argument] = [
            "native_include_root": .value(includeRoot.filePath), "CMAKE_CURRENT_SOURCE_DIR": root, "CMAKE_CURRENT_LIST_DIR": root, "PROJECT_SOURCE_DIR": root,
            "CMAKE_SOURCE_DIR": .value(sourceRoot.filePath)
        ]
        let substitution = unsafe Self.substitution.matchingSemantics(.unicodeScalar)
        let tokens = unsafe source.trimmingPrefix("\u{FEFF}").matches(of: Self.token.matchingSemantics(.unicodeScalar)).filter { $0.0.first != "#" }
        var depth = 0
        let commands = tokens.split { token in
            depth += token.0 == "(" ? 1 : token.0 == ")" ? -1 : 0
            return token.0 == ")" && depth == 0
        }.compactMap { statement in statement.first.map { (name: $0.0.lowercased(), words: statement.dropFirst(2)) } }

        func expand(_ word: Substring) -> Argument {
            var unresolved: Argument?
            let value =
                word.contains("$") || word.contains("\\")
                ? String(word).replacing(substitution) { match -> String in
                    let symbol = match.2.flatMap { symbols[String($0)] }
                    unresolved = unresolved ?? (match.1 == nil && symbol?.text == nil ? symbol ?? .unresolved(String(word)) : nil)
                    return switch match.1 {
                    case nil: symbol?.text ?? String(match.0)
                    case "n": "\n"
                    case "r": "\r"
                    case "t": "\t"
                    case "\n", "\r\n": ""
                    case ";": "\\;"
                    case let escaped?: String(escaped)
                    }
                } : String(word)
            return unresolved ?? .value(value)
        }

        func list(_ operation: String, _ arguments: ArraySlice<Argument>) -> [String: Argument] {
            arguments.first?.text.map { name in
                let before = symbols[name]?.elements ?? []
                let items = Array(arguments.dropFirst())
                let after: [Argument]? =
                    switch operation {
                    case "APPEND": before + items
                    case "PREPEND": items + before
                    case "REMOVE_ITEM": items.first { $0.text == nil }.map { [$0] } ?? before.filter { !items.contains($0) }
                    case "REMOVE_DUPLICATES": before.distinct(by: \.self)
                    case "REVERSE": Array(before.reversed())
                    default: nil
                    }
                return after.map { [name: .joined($0)] } ?? [:]
            } ?? [:]
        }

        func items(_ arguments: ArraySlice<Argument>) -> [Argument] {
            switch arguments.first?.text {
            case "IN":
                arguments.dropFirst().clauses(["LISTS", "ITEMS"]).flatMap { keyword, values in
                    keyword == "ITEMS" ? Array(values) : values.flatMap { key in key.text.map { symbols[$0]?.elements ?? [.unresolved($0)] } ?? [key] }
                }
            default: Array(arguments)
            }
        }

        var types: [Property: Argument] = [:]
        func sources(_ target: Argument, _ arguments: ArraySlice<Argument>) -> [(Property, [Argument])] {
            arguments.scopes.filter { $0.values.first?.text == "FILE_SET" }.flatMap { scope, words -> [(Property, [Argument])] in
                words.clauses(["FILE_SET"]).flatMap { _, clause -> [(Property, [Argument])] in
                    let fields = Dictionary(grouping: clause.dropFirst().clauses(["TYPE", "BASE_DIRS", "FILES"]), by: \.keyword).mapValues { $0.flatMap(\.values) }
                    let name = clause.first ?? .unresolved("FILE_SET")
                    let header = Property.headers(target, set: name)
                    let type = fields["TYPE"]?.first ?? types[header] ?? name
                    types[header] = type
                    let files = fields["FILES", default: []].flatMap(\.elements)
                    let bases = scope == "PRIVATE" ? [] : fields["BASE_DIRS", default: []].flatMap(\.elements)
                    return switch (name, type) {
                    case (.unresolved, _): [(.headers(target), [name]), (.files, files)]
                    case (_, .unresolved): [(header, [type]), (.files, files)]
                    case (_, .value("HEADERS")): [(header, files), (.files, files), (.bases, bases)]
                    default: [(.files, files)]
                    }
                }
            }
        }

        func evaluate(_ range: Range<Int>) -> [(Property, [Argument])] {
            let groups = sequence(state: range) { remaining -> [(Property, [Argument])]? in
                remaining.popFirst().map { index in
                    let command = commands[index]
                    let block = ["foreach", "function", "macro"].contains(command.name)
                    let end = block ? "end" + command.name : ""
                    var nesting = 0
                    let body = remaining.prefix { next in
                        nesting += commands[next].name == command.name ? 1 : commands[next].name == end ? -1 : 0
                        return block && nesting >= 0
                    }
                    remaining = remaining.dropFirst(body.count + (block ? 1 : 0))
                    let values = command.words.flatMap { word -> [Argument] in
                        switch (word.bracket, word.quoted) {
                        case (let bracket?, _): [.value(String(bracket))]
                        case (_, let quoted?): [expand(quoted)]
                        default: expand(word.0).elements
                        }
                    }
                    return values.first.map { first in
                        let tail = values.dropFirst()
                        func repeatBody(_ name: String) -> [(Property, [Argument])] {
                            let previous = symbols[name]
                            defer { symbols[name] = previous }
                            return items(tail).flatMap { item in
                                symbols[name] = item
                                let records = evaluate(body)
                                return item.text == nil ? records.map { ($0.0, [item]) } : records
                            }
                        }
                        let (bindings, records): ([String: Argument], [(Property, [Argument])]) =
                            switch (command.name, first.text) {
                            case ("project", let name?): (["PROJECT_NAME": first, name + "_SOURCE_DIR": root], [])
                            case ("set", let name?): ([name: .joined(tail)], [])
                            case ("unset", let name?): ([name: .value("")], [])
                            case ("list", let operation?): (list(operation, tail), [])
                            case ("foreach", let name?): ([:], repeatBody(name))
                            case ("foreach", nil): ([:], [(.unresolved, [first])])
                            case ("file", "GLOB_RECURSE"): ([:], [(.recursive, zip(tail, tail.dropFirst()).compactMap { previous, argument in previous == .value("RELATIVE") ? nil : argument })])
                            case ("add_library", _) where !tail.contains(.value("IMPORTED")) && tail.first != .value("ALIAS"): ([:], [(tail.first == .value("SHARED") ? .shared : .local, [first])])
                            case ("target_interface", _): ([:], [(.headers(first), [.headers])])
                            case ("target_sources", _): ([:], sources(first, tail))
                            case ("target_components", _): ([:], [(.components(first), tail.flatMap(\.elements))])
                            case ("target_link_libraries", _): ([:], [(.links(first), tail.exported)])
                            default: ([:], [])
                            }
                        symbols.merge(bindings, uniquingKeysWith: { _, value in value })
                        return first.text == nil && records.contains(where: { !$0.1.isEmpty }) ? [(.unresolved, [first])] : records
                    } ?? []
                }
            }
            return groups.flatMap { $0 }
        }

        properties = Dictionary(grouping: evaluate(commands.indices), by: \.0).mapValues { $0.flatMap(\.1) }
        project = symbols["PROJECT_NAME"]?.text
    }

    private subscript(property: Property) -> [Argument] {
        let values = properties[property, default: []]
        return switch property {
        case .headers(.value(let target), _), .components(.value(let target)), .links(.value(let target)):
            values.map { member in
                switch member {
                case .unresolved(let value): .unresolved("\(value) for \(target)")
                default: member
                }
            }
        default: values
        }
    }

    func recursiveDirectories(matching pattern: String) -> [URL] {
        self[.recursive].compactMap(\.text).filter { $0 == pattern || $0.hasSuffix("/" + pattern) }.map { directory.locating($0, as: .notDirectory).deletingLastPathComponent() }
    }

    func paths(bases: Bool = false) throws(PluginError) -> [URL] { self[bases ? .bases : .files].compactMap(\.text).map { directory.locating($0, as: bases ? .isDirectory : .notDirectory) } }

    func interface(in files: [URL], excluding map: String) throws(PluginError) -> [URL] {
        let manifest = directory.appending(component: "CMakeLists.txt")
        let exclusion = unsafe Self.exclusion.matchingSemantics(.unicodeScalar)
        let excluded = Set(map.split(whereSeparator: \.isNewline).compactMap { line in line.wholeMatch(of: exclusion).map { Array("\(directory.filePath)/\($0.1)".utf8) } })
        let headers = files.filter { $0.pathExtension == "h" && (excluded.isEmpty || !excluded.contains(Array($0.filePath.utf8))) }.ordered
        let shared = self[.shared]
        let local = Set(self[.local]).subtracting(shared)
        let declared = local.union(shared)
        let seeds = shared.flatMap { library -> [Argument] in
            let components = self[.components(library)].distinct(by: \.self)
            let queue = sequence(first: (members: components, visited: Set(components))) { level in
                let links = level.members.flatMap { self[.links($0)] }
                let next = links.filter { (local.contains($0) || $0.text == nil) && !level.visited.contains($0) }.distinct(by: \.self)
                return next.isEmpty ? nil : (next, level.visited.union(next))
            }
            let contributed = queue.flatMap(\.members).flatMap { member -> [Argument] in
                switch member {
                case .unresolved: [member]
                case .value(let name) where !declared.contains(member): [.unresolved("component \(name) for \(library.text ?? name)")]
                default: self[.headers(member)]
                }
            }
            return self[.headers(library)] + self[.headers(library, set: .value("components"))] + contributed
        }
        let entries = self[.unresolved] + seeds
        let glob = entries.firstIndex(of: .headers)
        let groups = try entries.enumerated().map { index, entry throws(PluginError) -> [URL] in
            switch entry {
            case .headers: index == glob ? headers : []
            case .value(let path): [directory.locating(path, as: .notDirectory)]
            case .unresolved(let source): throw .declaration(manifest, source)
            }
        }
        return groups.joined().lazy.filter { $0.pathExtension == "h" }.distinct { Array($0.filePath.utf8) }
    }
}

struct InterfaceDigest {
    let executable: URL
    let script: URL
    let arguments: [String]
    let environment: [String: String]
    let inputs: [URL]

    init(_ graph: NativeModules, root: URL, search: [URL] = [], headers: [URL], reading: [URL]) throws(any Error) {
        executable = try graph.cmake.get()
        script = graph.checkout.appending(path: ".config/cmake/digest.cmake")
        let settings = ["CMAKE_PREFIX_PATH", "CMAKE_PROGRAM_PATH", "CMAKE_APPBUNDLE_PATH"] + (headers.isEmpty ? [] : ["INTERFACE_DIGEST_SCANNER"])
        arguments =
            ["-Dinterface_root:PATH=\(root.filePath)"]
            + [("include", search), ("headers", headers)].filter { !$0.1.isEmpty }.map { name, files in "-Dinterface_\(name):STRING=\(files.map(\.filePath).joined(separator: ";"))" }
        environment = graph.compilerEnvironment(including: settings).merging(["PATH": graph.path.map(\.filePath).joined(separator: ":")], uniquingKeysWith: { _, value in value })
        inputs = graph.inputs(reading + [script, executable])
    }

    func command(_ name: String, writing content: String, to output: URL) -> Command {
        .buildCommand(
            displayName: "Generate \(name) interface digest", executable: executable,
            arguments: arguments + ["-Dinterface_output:FILEPATH=\(output.filePath)", "-Dinterface_content:STRING=\(content)", "-P", script.filePath], environment: environment, inputFiles: inputs,
            outputFiles: [output])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ArraySlice where Element == Argument {
    fileprivate func clauses(_ keywords: Set<String>) -> [(keyword: String, values: Self)] {
        let starts = indices.compactMap { index in self[index].text.flatMap { keywords.contains($0) ? (index, $0) : nil } }
        let ends = starts.dropFirst().map(\.0) + [endIndex]
        return zip(starts, ends).map { start, end in (start.1, self[(start.0 + 1)..<end]) }
    }

    fileprivate var scopes: [(keyword: String, values: Self)] { clauses(["PUBLIC", "PRIVATE", "INTERFACE"]) }

    fileprivate var exported: [Argument] {
        let groups = scopes
        let visible = groups.isEmpty ? Array(self) : groups.filter { $0.keyword != "PRIVATE" }.flatMap(\.values)
        return visible.flatMap(\.elements).filter { value in
            switch value {
            case .headers: false
            case .unresolved(let source): !source.contains("$<")
            case .value(let name): !name.hasPrefix("-") && !name.contains(where: { "$/".contains($0) })
            }
        }
    }
}

extension NativeModules {
    func manifest(at file: URL) throws(any Error) -> CMake? {
        let directory = file.deletingLastPathComponent()
        return try file.isFile ? CMake(directory: directory, includeRoot: root, source: contents(of: file), sourceRoot: destination(directory).lies(in: destination(root)) ? checkout : directory) : nil
    }
}
