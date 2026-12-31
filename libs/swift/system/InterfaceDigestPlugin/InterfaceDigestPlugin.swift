internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    fileprivate var filePath: String { path(percentEncoded: false) }

    fileprivate var headers: [URL] {
        get throws(any Error) { try FileManager.default.subpathsOfDirectory(atPath: filePath).sorted().filter { path in path.hasSuffix(".h") }.map { path in appending(path: path) } }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct InterfaceDigestPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws(any Error) -> [Command] {
        let checkout = URL(filePath: #filePath).appending(path: "../../../../..").standardizedFileURL
        let (root, script) = (checkout.appending(path: "libs/cpp"), checkout.appending(path: ".config/cmake/digest.cmake"))
        let conditions = Set((target as? SwiftSourceModuleTarget)?.compilationConditions ?? [])
        return try target.recursiveTargetDependencies.filter { module in conditions.contains("INTERFACE_DIGEST_\(module.name)") }.map { module -> Command in
            let output = context.pluginWorkDirectoryURL.appending(component: "\(module.name)Interface.swift")
            let headers = try module.directoryURL.headers.map(\.filePath).joined(separator: ";")
            return .buildCommand(
                displayName: "Generate \(module.name) interface digest", executable: URL(filePath: "/usr/bin/env"),
                arguments: [
                    "cmake", "-Dinterface_root:PATH=\(root.filePath)", "-Dinterface_headers:STRING=\(headers)", "-Dinterface_output:FILEPATH=\(output.filePath)",
                    "-Dinterface_content:STRING=let interfaceDigestFor\(module.name): UInt64 = 0x@digest@", "-P", script.filePath
                ], inputFiles: try root.headers + [script], outputFiles: [output])
        }
    }
}
