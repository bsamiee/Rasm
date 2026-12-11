internal import Foundation
internal import PackagePlugin

// --- [MODELS] --------------------------------------------------------------------------

private struct ShaderManifest: Decodable, Sendable {
    let output: String
    let config: String?
    let includes: [String]?
    let headers: [String]?
    let sources: [String]
    let deploymentTarget: String?
    let flags: [String]?
}

// --- [ERRORS] --------------------------------------------------------------------------

private enum ShaderPluginError: Error, CustomStringConvertible {
    case missingManifest(URL)
    case emptySources(URL)

    var description: String {
        switch self {
            case .missingManifest(let url): "Missing shaders.json manifest at \(url.path(percentEncoded: false))"
            case .emptySources(let url): "No Metal source files matched shaders.json at \(url.path(percentEncoded: false))"
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func containsGlobMeta(_ text: some StringProtocol) -> Bool {
    text.contains { character in character == "*" || character == "?" || character == "[" }
}

private func staticPrefixComponents(of entry: String) -> [String] {
    entry.split(separator: "/").prefix { component in !containsGlobMeta(component) }.map(String.init)
}

private func resolveBaseURL(for entry: String, packageURL: URL, targetURL: URL) -> URL {
    guard !entry.hasPrefix("./"), !entry.hasPrefix("../") else { return targetURL }
    let prefixComponents: [String] = staticPrefixComponents(of: entry)
    let probePath: String = prefixComponents.isEmpty ? entry : prefixComponents.joined(separator: "/")
    let packageProbe: URL = packageURL.appending(path: probePath)
    return FileManager.default.fileExists(atPath: packageProbe.path(percentEncoded: false)) ? packageURL : targetURL
}

private func resolvePath(_ entry: String, packageURL: URL, targetURL: URL) -> URL {
    let base: URL = resolveBaseURL(for: entry, packageURL: packageURL, targetURL: targetURL)
    return base.appending(path: entry).standardizedFileURL
}

private func globRegex(for pattern: String) throws -> Regex<AnyRegexOutput> {
    let body: String = pattern.replacing(/\*\*\/|\*\*|\*|\?|[.+()\[\]{}^$|\\]/) { match in
        switch match.output {
            case "**/": "(?:.+/)?"
            case "**": ".*"
            case "*": "[^/]*"
            case "?": "[^/]"
            default: "\\\(match.output)"
        }
    }
    return try Regex("^\(body)$")
}

private func expandSources(_ entries: [String], packageURL: URL, targetURL: URL) throws -> [URL] {
    let resolved: Set<URL> = Set(
        try entries.flatMap { entry -> [URL] in
            let baseURL: URL = resolveBaseURL(for: entry, packageURL: packageURL, targetURL: targetURL).standardizedFileURL
            guard containsGlobMeta(entry) else {
                let fileURL: URL = baseURL.appending(path: entry).standardizedFileURL
                return FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) ? [fileURL] : []
            }
            let searchRoot: URL = staticPrefixComponents(of: entry).reduce(baseURL) { current, component in current.appending(path: component) }
            guard FileManager.default.fileExists(atPath: searchRoot.path(percentEncoded: false)) else { return [] }
            let normalizedPattern: String = entry.hasPrefix("./") ? String(entry.dropFirst(2)) : entry
            let regex: Regex<AnyRegexOutput> = try globRegex(for: normalizedPattern)
            let rawBase: String = baseURL.path(percentEncoded: false)
            let basePrefix: String = rawBase.hasSuffix("/") ? rawBase : "\(rawBase)/"
            return try enumerateFiles(under: searchRoot).filter { candidate in
                let fullPath: String = candidate.path(percentEncoded: false)
                return fullPath.hasPrefix(basePrefix) && String(fullPath.dropFirst(basePrefix.count)).wholeMatch(of: regex) != nil
            }
        }
    )
    return resolved.sorted { lhs, rhs in lhs.path(percentEncoded: false) < rhs.path(percentEncoded: false) }
}

private func collectHeaders(under directories: [URL]) throws -> [URL] {
    let headers: Set<URL> = Set(
        try directories.flatMap { directory in
            try enumerateFiles(under: directory).filter { file in
                file.pathExtension == "h" || file.pathExtension == "hpp"
            }
        }
    )
    return headers.sorted { lhs, rhs in lhs.path(percentEncoded: false) < rhs.path(percentEncoded: false) }
}

private func enumerateFiles(under root: URL) throws -> [URL] {
    guard
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles],
        )
    else {
        return []
    }
    return try enumerator.compactMap { item in
        guard let itemURL = item as? URL else { return nil }
        let values: URLResourceValues = try itemURL.resourceValues(forKeys: [.isRegularFileKey])
        return values.isRegularFile == true ? itemURL.standardizedFileURL : nil
    }
}

private func readManifestData(at manifestURL: URL) throws -> Data {
    do {
        return try Data(contentsOf: manifestURL)
    } catch CocoaError.fileReadNoSuchFile {
        throw ShaderPluginError.missingManifest(manifestURL)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@main
struct MetalShaderPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: any Target) throws -> [Command] {
        let manifestURL: URL = target.directoryURL.appending(path: "shaders.json")
        let manifestData: Data = try readManifestData(at: manifestURL)
        let manifest: ShaderManifest = try JSONDecoder().decode(ShaderManifest.self, from: manifestData)
        let packageURL: URL = context.package.directoryURL
        let targetURL: URL = target.directoryURL
        let configURL: URL? = manifest.config.map { path in resolvePath(path, packageURL: packageURL, targetURL: targetURL) }
        let includeURLs: [URL] = (manifest.includes ?? []).map { path in resolvePath(path, packageURL: packageURL, targetURL: targetURL) }
        let headerDirectories: [URL] = (manifest.headers ?? manifest.includes ?? []).map { path in resolvePath(path, packageURL: packageURL, targetURL: targetURL) }
        let sourceURLs: [URL] = try expandSources(manifest.sources, packageURL: packageURL, targetURL: targetURL)
        guard !sourceURLs.isEmpty else {
            throw ShaderPluginError.emptySources(manifestURL)
        }
        let headerURLs: [URL] = try collectHeaders(under: headerDirectories)
        let outputName: String = manifest.output.hasSuffix(".metallib") ? manifest.output : "\(manifest.output).metallib"
        let outputURL: URL = context.pluginWorkDirectoryURL.appending(path: outputName)
        let configArguments: [String] = configURL.map { url in ["--config", url.path(percentEncoded: false)] } ?? []
        let includeArguments: [String] = includeURLs.flatMap { url in ["-I", url.path(percentEncoded: false)] }
        let sourceArguments: [String] = sourceURLs.map { url in url.path(percentEncoded: false) }
        let arguments: [String] =
            ["-sdk", "macosx", "metal"]
            + configArguments
            + ["-mmacosx-version-min=\(manifest.deploymentTarget ?? "27.0")"]
            + (manifest.flags ?? [])
            + ["-gline-tables-only"]
            + includeArguments
            + sourceArguments
            + ["-o", outputURL.path(percentEncoded: false)]
        let inputFiles: [URL] = [manifestURL] + (configURL.map { url in [url] } ?? []) + sourceURLs + headerURLs
        return [
            .buildCommand(
                displayName: "Compile Metal shaders to \(outputName)",
                executable: URL(filePath: "/usr/bin/xcrun"),
                arguments: arguments,
                inputFiles: inputFiles,
                outputFiles: [outputURL],
            )
        ]
    }
}
