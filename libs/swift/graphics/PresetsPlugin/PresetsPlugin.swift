internal import Foundation
internal import PackagePlugin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    fileprivate var filePath: String { path(percentEncoded: false) }

    fileprivate func files(_ extensions: Set<String>) throws -> [URL] {
        try FileManager.default.subpathsOfDirectory(atPath: filePath).sorted().map { path in appending(path: path) }.filter { file in extensions.contains(file.pathExtension) }
    }
}

extension Target {
    fileprivate var modules: [any Target] {
        dependencies.flatMap { dependency -> [any Target] in
            switch dependency {
            case .target(let target): [target]
            case .product(let product): product.targets
            @unknown default: []
            }
        }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main struct PresetsPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws -> [Command] {
        let include = context.package.directoryURL.appending(path: "libs/cpp", directoryHint: .isDirectory)
        let lender = include.appending(path: "graphics/shading", directoryHint: .isDirectory)
        let generator = lender.appending(path: "listing", directoryHint: .isDirectory)
        let native = ["DRIVERKIT", "IPHONEOS", "TVOS", "WATCHOS", "XROS"].flatMap { platform in ["-u", "\(platform)_DEPLOYMENT_TARGET"] }
        let layouts = target.modules.compactMap { module in module as? ClangSourceModuleTarget }
        let stated = Set(target.modules.filter { module in !(module is ClangSourceModuleTarget) }.flatMap(\.recursiveTargetDependencies).map(\.id))
        return try layouts.filter { layout in !stated.contains(layout.id) }.compactMap { layout in
            let (documents, headers) = try (layout.directoryURL.files(["json"]), layout.directoryURL.files(["h"]))
            let isListed = try !documents.isEmpty || headers.contains { header in try String(contentsOf: header, encoding: .utf8).contains("PARAMETER(") }
            let lent = layout.recursiveTargetDependencies.compactMap { module in module as? ClangSourceModuleTarget }
            let read = layouts.filter { module in lent.contains { $0.id == module.id } }
            let imports = ["public import \(layout.name)"] + read.map { module in "internal import \(module.name)" } + (target.name == "Rendering" ? [] : ["public import Rendering"])
            let output = context.pluginWorkDirectoryURL.appending(component: "\(layout.name)Presets.swift")
            return !isListed
                ? nil
                : .buildCommand(
                    displayName: "Generate the looks and controls of \(layout.name)", executable: URL(filePath: "/usr/bin/env"),
                    arguments: native + [
                        "LISTING_IMPORTS=\(imports.joined(separator: "\n"))", "LISTING_PROTOCOLS=NativeRecord ListedRecord", generator.appending(component: "listing.sh").filePath, output.filePath,
                        include.filePath, layout.directoryURL.filePath, lender.filePath
                    ],
                    inputFiles: try documents + headers + lent.flatMap { module in try module.directoryURL.files(["h"]) } + lender.files(["json"]) + generator.files(["in", "jq", "sh"]),
                    outputFiles: [output])
        }
    }
}
