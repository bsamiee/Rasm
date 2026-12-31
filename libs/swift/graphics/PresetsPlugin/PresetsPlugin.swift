internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    fileprivate var filePath: String { path(percentEncoded: false) }

    fileprivate func files(_ extensions: Set<String>) throws(any Error) -> [URL] {
        try FileManager.default.subpathsOfDirectory(atPath: filePath).sorted().map { path in appending(path: path) }.filter { file in extensions.contains(file.pathExtension) }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main private struct PresetsPlugin: BuildToolPlugin {
    private static let generator: Set<String> = ["h", "in", "jq", "sh"]

    func createBuildCommands(context: PluginContext, target: any Target) throws(any Error) -> [Command] {
        let folder = context.pluginWorkDirectoryURL
        let modules = target.recursiveTargetDependencies
        switch target {
        case let layout as ClangSourceModuleTarget: return [try listing(of: layout, beside: modules, reading: Self.generator, into: folder.appending(component: "limits.cpp"))]
        case let client as SwiftSourceModuleTarget:
            let selected = modules.filter { module in client.compilationConditions.contains("PRESETS_\(module.name)") }
            let isOwner = client.name == "Rendering"
            let isShared = context.package.targets.contains { module in module.name == "Rendering" }
            let isImporter = modules.contains { module in module.name == "Rendering" }
            let attribute = isShared ? "" : "@retroactive "
            let protocols = isOwner || isImporter ? ["\(attribute)NativeRecord", "@unsafe \(attribute)ListedRecord", "\(attribute)NativeChoice"] : []
            return try selected.enumerated().map { index, layout -> Command in
                let native = (layout is SystemLibraryTarget ? modules : layout.recursiveTargetDependencies).filter { module in !(module is SwiftSourceModuleTarget) && module.id != layout.id }
                let imports = ["public import \(layout.name)"] + (isImporter ? ["public import Rendering"] : []) + native.map { module in "internal import \(module.name)" }
                let settings = [
                    "LISTING_IMPORTS=\(imports.joined(separator: "\n"))", "LISTING_PROTOCOLS=\(protocols.joined(separator: "\n"))", "LISTING_PACKAGE_RECORDS=\(isShared ? "1" : "")",
                    "LISTING_PACKAGE_ROOTS=\(isOwner && index == 0 ? "parameter_step" : "")"
                ]
                let output = folder.appending(component: "\(layout.name)Presets.swift")
                return try listing(of: layout, beside: native, reading: Self.generator.union(["json", "metal", "modulemap"]), into: output, settings: settings)
            }
        default: return []
        }
    }

    private func listing(of layout: any Target, beside native: [any Target], reading extensions: Set<String>, into output: URL, settings: [String] = []) throws(any Error) -> Command {
        let checkout = URL(filePath: #filePath).appending(path: "../../../../..").standardizedFileURL
        let script = checkout.appending(path: "libs/cpp/data/parameters/listing/listing.sh")
        let path = [checkout.appending(path: ".cache/listing-tools/bin").filePath, ProcessInfo.processInfo.environment["PATH"]].compactMap(\.self).joined(separator: ":")
        let platforms = ["DRIVERKIT", "IPHONEOS", "TVOS", "WATCHOS", "XROS"].flatMap { platform in ["-u", "\(platform)_DEPLOYMENT_TARGET"] }
        let module = layout as? ClangSourceModuleTarget
        let lenders = try native.filter { module in try !module.directoryURL.files(extensions.intersection(["json"])).isEmpty }
        let roots = [module?.publicHeadersDirectoryURL ?? layout.directoryURL] + (module?.headerSearchPaths ?? []).map { path in layout.directoryURL.appending(path: path) }
        let folders = [script.filePath, output.filePath, roots.map(\.filePath).joined(separator: ";")] + ([layout] + lenders).map(\.directoryURL.filePath)
        return .buildCommand(
            displayName: "Generate \(output.lastPathComponent) from \(layout.name)", executable: URL(filePath: "/usr/bin/env"),
            arguments: platforms + ["PATH=\(path)"] + settings + folders + ["--"] + (module?.preprocessorDefinitions ?? []).map { definition in "-D\(definition)" },
            inputFiles: try ([layout] + native).flatMap { module in try module.directoryURL.files(extensions) }, outputFiles: [output])
    }
}
