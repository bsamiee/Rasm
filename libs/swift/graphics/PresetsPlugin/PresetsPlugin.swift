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
        func reached(_ layout: ClangSourceModuleTarget) -> [ClangSourceModuleTarget] { layout.recursiveTargetDependencies.compactMap { module in module as? ClangSourceModuleTarget } }
        func command(_ name: String, _ layout: ClangSourceModuleTarget, _ output: String, settings: [String] = [], lenders: [URL] = []) throws -> Command {
            let output = context.pluginWorkDirectoryURL.appending(component: output)
            return .buildCommand(
                displayName: name, executable: URL(filePath: "/usr/bin/env"),
                arguments: native + settings + [generator.appending(component: "listing.sh"), output, include, layout.directoryURL].map(\.filePath) + lenders.map(\.filePath),
                inputFiles: try layout.directoryURL.files(["h", "json"]) + reached(layout).flatMap { module in try module.directoryURL.files(["h"]) } + lenders.flatMap { try $0.files(["json"]) }
                    + generator.files(["in", "jq", "sh"]),
                outputFiles: [output])
        }
        func presets() throws -> [Command] {
            let layouts = target.modules.compactMap { module in module as? ClangSourceModuleTarget }
            let stated = Set(target.modules.filter { module in !(module is ClangSourceModuleTarget) }.flatMap(\.recursiveTargetDependencies).map(\.id))
            return try layouts.filter { layout in !stated.contains(layout.id) }.compactMap { layout in
                let headers = try layout.directoryURL.files(["h"])
                let isListed =
                    try !layout.directoryURL.files(["json"]).isEmpty || headers.contains { header in try String(contentsOf: header, encoding: .utf8).contains("PARAMETER(") }
                let lent = reached(layout)
                let read = layouts.filter { module in lent.contains { $0.id == module.id } }
                let imports = ["public import \(layout.name)"] + read.map { module in "internal import \(module.name)" } + (target.name == "Rendering" ? [] : ["public import Rendering"])
                return !isListed
                    ? nil
                    : try command(
                        "Generate the looks and controls of \(layout.name)", layout, "\(layout.name)Presets.swift",
                        settings: ["LISTING_IMPORTS=\(imports.joined(separator: "\n"))", "LISTING_PROTOCOLS=NativeRecord ListedRecord"], lenders: [lender])
            }
        }
        return try (target as? ClangSourceModuleTarget).map { layout in [try command("Generate the limits of \(layout.name)", layout, "limits.cpp")] } ?? presets()
    }
}
