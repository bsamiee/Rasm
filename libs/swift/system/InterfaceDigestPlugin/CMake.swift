internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ArraySlice<String> {
    func clauses(_ names: Set<String>) -> [Self] {
        let starts = indices.filter { names.contains(self[$0]) }
        return zip(starts, starts.dropFirst() + [endIndex]).map { start, end in self[start..<end] }
    }
}

extension NativeModules {
    func manifest(at file: URL) throws(any Error) -> CMake? { try file.kind == nil ? nil : CMake(directory: file.deletingLastPathComponent(), includeRoot: root, source: contents(of: file)) }
}

// --- [TYPES] ---------------------------------------------------------------------------

struct CMake {
    let directory: URL
    private let includeRoot: URL
    private let calls: [String: [[String]]]

    var project: String? { arguments(for: "project").first?.first.map(Self.literal) }

    init(directory: URL, includeRoot: URL, source: String) {
        self.directory = directory
        self.includeRoot = includeRoot
        let text = source.replacing(#/"(?:\\.|[^"\\])*"|#\[\[(?s:.*?)\]\]|#[^\n]*/#) { token in token.output.hasPrefix("#") ? " " : String(token.output) }
        let commands = text.matches(
            of: #/(?i)\b(project|add_library|set|list|foreach|target_interface|target_sources|target_components|target_link_libraries|file)\s*\(((?:[^()"\\]|\\.|"(?:\\.|[^"\\])*"|\([^()]*\))*)\)/#)
        calls = Dictionary(grouping: commands) { $0.1.lowercased() }.mapValues { group in group.map { $0.2.matches(of: #/"(?:\\.|[^"\\])*"|(?:\\.|[^\s\\"])+/#).map { String($0.output) } } }
    }

    func arguments(for command: String) -> [[String]] { calls[command, default: []] }

    func paths(for target: String? = nil, bases: Bool = false) throws(any Error) -> [URL] {
        let sources = arguments(for: "target_sources").filter { target == nil || $0.first == target }
        let scopes = sources.flatMap { $0.dropFirst().clauses(["PUBLIC", "INTERFACE", "PRIVATE"]) }
        let visible = scopes.filter { scope in target == nil ? !bases || scope.first != "PRIVATE" : scope.first == "PUBLIC" }
        let sets = visible.flatMap { scope in scope.clauses(["FILE_SET"]) }
        let selected = sets.filter { set in
            let headers = set.dropFirst().first == "HEADERS"
            return headers || target == nil && (!bases || set.dropFirst(2).starts(with: ["TYPE", "HEADERS"]))
        }
        let paths = selected.flatMap { set in set.dropFirst(2).clauses(["BASE_DIRS", "FILES", "TYPE"]) }
        let keyword = bases ? "BASE_DIRS" : "FILES"
        let entries = paths.filter { $0.first == keyword }.flatMap { $0.dropFirst() }.map(Self.literal)
        return try resolve(entries, as: bases ? .isDirectory : .notDirectory, required: target != nil)
    }

    func resolve(_ entries: [String], as hint: URL.DirectoryHint, required: Bool = false) throws(any Error) -> [URL] {
        let variable = "${native_include_root}"
        return try entries.compactMap { value -> URL? in
            let rooted = value == variable || value.hasPrefix(variable + "/")
            let path = rooted ? String(value.dropFirst(variable.count).drop { $0 == "/" }) : value
            return switch path.firstIndex(of: "$") {
            case .some where required: throw PluginError.declaration(directory.appending(component: "CMakeLists.txt"), value)
            case .some: nil
            case nil where rooted && path.isEmpty: includeRoot
            case nil: URL(filePath: path, directoryHint: hint, relativeTo: rooted ? includeRoot : directory).absoluteURL
            }
        }
    }

    static func literal(_ token: String) -> String {
        let text = token.hasPrefix("\"") ? String(token.dropFirst().dropLast()) : token
        return text.replacing(/\\(.)/) { String($0.1) }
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
        inputs = (reading + [script, executable]).inputs
    }

    func command(_ name: String, writing content: String, to output: URL) -> Command {
        .buildCommand(
            displayName: "Generate \(name) interface digest", executable: executable,
            arguments: arguments + ["-Dinterface_output:FILEPATH=\(output.filePath)", "-Dinterface_content:STRING=\(content)", "-P", script.filePath], environment: environment, inputFiles: inputs,
            outputFiles: [output])
    }
}
