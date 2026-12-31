internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ArraySlice<String> {
    func clauses(_ names: Set<String>) -> [Self] {
        let starts = indices.filter { names.contains(self[$0]) }
        return zip(starts, starts.dropFirst() + [endIndex]).map { start, end in self[start..<end] }
    }
}

extension NativeModules { func manifest(at file: URL) throws(any Error) -> CMake? { try file.kind == nil ? nil : CMake(directory: file.deletingLastPathComponent(), source: contents(of: file)) } }

// --- [TYPES] ---------------------------------------------------------------------------

struct CMake {
    let directory: URL
    let calls: [(name: String, arguments: [String])]

    var project: String? { calls.first { $0.name == "project" }?.arguments.first.map(Self.literal) }
    var shared: [String] { calls.filter { call in call.name == "add_library" && call.arguments.dropFirst().first == "SHARED" && !call.arguments.contains("IMPORTED") }.compactMap(\.arguments.first) }

    init(directory: URL, source: String) {
        self.directory = directory
        let text = source.replacing(#/"(?:\\.|[^"\\])*"|#\[\[(?s:.*?)\]\]|#[^\n]*/#) { token in token.output.hasPrefix("#") ? " " : String(token.output) }
        calls = text.matches(
            of: #/(?i)\b(project|add_library|set|list|foreach|target_interface|target_sources|target_components|target_link_libraries|file)\s*\(((?:[^()"\\]|\\.|"(?:\\.|[^"\\])*"|\([^()]*\))*)\)/#
        ).map { call in
            let arguments = call.2.matches(of: #/"(?:\\.|[^"\\])*"|(?:\\.|[^\s\\"])+/#).map { String($0.output) }
            return (call.1.lowercased(), arguments)
        }
    }

    func paths(for target: String? = nil, bases: Bool = false) -> [String] {
        let sources = calls.filter { call in call.name == "target_sources" && (target == nil || call.arguments.first == target) }
        let scopes = sources.flatMap { call in call.arguments.dropFirst().clauses(["PUBLIC", "INTERFACE", "PRIVATE"]) }
        let visible = scopes.filter { scope in target == nil ? !bases || scope.first != "PRIVATE" : scope.first == "PUBLIC" }
        let sets = visible.flatMap { scope in scope.clauses(["FILE_SET"]) }
        let selected = sets.filter { set in
            let headers = set.dropFirst().first == "HEADERS"
            return headers || target == nil && (!bases || set.dropFirst(2).starts(with: ["TYPE", "HEADERS"]))
        }
        let paths = selected.flatMap { set in set.dropFirst(2).clauses(["BASE_DIRS", "FILES", "TYPE"]) }
        let keyword = bases ? "BASE_DIRS" : "FILES"
        return paths.filter { clause in clause.first == keyword }.flatMap { clause in clause.dropFirst().map(Self.literal) }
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
        let path = graph.path
        let program = try graph.cmake.get()
        let script = graph.checkout.appending(path: ".config/cmake/digest.cmake")
        let settings = ["CMAKE_PREFIX_PATH", "CMAKE_PROGRAM_PATH", "CMAKE_APPBUNDLE_PATH"] + (headers.isEmpty ? [] : ["INTERFACE_DIGEST_SCANNER"])
        executable = program
        self.script = script
        arguments =
            ["-Dinterface_root:PATH=\(root.filePath)"] + (search.isEmpty ? [] : ["-Dinterface_include:STRING=\(search.map(\.filePath).joined(separator: ";"))"])
            + (headers.isEmpty ? [] : ["-Dinterface_headers:STRING=\(headers.map(\.filePath).joined(separator: ";"))"])
        environment = graph.compilerEnvironment.merging(graph.environment.filter { settings.contains($0.key) }, uniquingKeysWith: { _, value in value }).merging(
            ["PATH": path.map(\.filePath).joined(separator: ":")], uniquingKeysWith: { _, value in value })
        inputs = (reading + [script, program]).inputs
    }

    func command(_ name: String, writing content: String, to output: URL) -> Command {
        .buildCommand(
            displayName: "Generate \(name) interface digest", executable: executable,
            arguments: arguments + ["-Dinterface_output:FILEPATH=\(output.filePath)", "-Dinterface_content:STRING=\(content)", "-P", script.filePath], environment: environment, inputFiles: inputs,
            outputFiles: [output])
    }
}
