import Foundation
import System
import XcodeProjectFormat

// --- [CONSTANTS] -----------------------------------------------------------------------

let application = XCSchema.ProductTypeID(abbreviatedRepresentation: "application")
let feedKey = "SUFeedURL"
let infoPlistFeedSetting = "INFOPLIST_KEY_SUFeedURL"

// --- [MODELS] --------------------------------------------------------------------------

struct Tree {
    let built: [FilePath]
    private let ids: [XCSchema.ObjectID: (path: FilePath?, file: String)]
    private let names: [[String]: (path: FilePath?, file: String)]

    init(_ references: [XCSchema.Reference], root: FilePath) {
        func nodes(_ references: [XCSchema.Reference], group: FilePath?, names: [String]) -> [(names: [String], id: XCSchema.ObjectID?, path: FilePath?, file: String, built: Bool)] {
            references.flatMap { reference in
                let (name, path, id, built, children): (String?, XCSchema.FilePath, XCSchema.ObjectID?, Bool, [XCSchema.Reference]) =
                    switch reference {
                    case .fileReference(let file): (nil, file.path, file.objectID, !file.buildFiles.isEmpty, [])
                    case .group(let group): (group.name, group.path, group.objectID, false, group.children)
                    case .folder(let folder): (nil, folder.path, folder.objectID, !folder.targets.isEmpty, [])
                    case .variantGroup(let group): (group.name, group.path, group.objectID, !group.buildFiles.isEmpty, group.children.map(XCSchema.Reference.fileReference))
                    case .versionGroup(let group): (group.name, group.path, group.objectID, !group.buildFiles.isEmpty, group.children.map(XCSchema.Reference.fileReference))
                    }
                let location: FilePath? =
                    switch path.base {
                    case .group: group.map { folder in joined(folder, path.path) }
                    case .project, .absolute: joined(root, path.path)
                    case .developer, .buildProducts, .sdk, .sourceRoot: nil
                    }
                let file = FilePath(path.path).lastComponent?.string ?? path.path
                let named = names + [name ?? file]
                return [(named, id, location, file, built)] + nodes(children, group: location, names: named)
            }
        }
        let tree = nodes(references, group: root, names: [])
        built = tree.filter(\.built).compactMap(\.path)
        ids = Dictionary(tree.compactMap { node in node.id.map { id in (id, (node.path, node.file)) } }) { first, _ in first }
        names = Dictionary(tree.map { node in (node.names, (node.path, node.file)) }) { first, _ in first }
    }

    func node(of reference: XCSchema.GroupTreeReference) -> (path: FilePath?, file: String)? {
        switch reference {
        case .objectID(let id): ids[id]
        case .namePath(let path): names[path.components.map(\.description)]
        }
    }

    func path(of reference: XCSchema.GroupTreeAnchoredReference) -> FilePath? {
        node(of: reference.anchor).flatMap(\.path).map { anchor in reference.relativePath.map { relative in joined(anchor, relative.description) } ?? anchor }
    }
}

struct Updates: Decodable {
    enum CodingKeys: String, CodingKey { case feed = "SUFeedURL" }

    let feed: String?
}

struct Analysis {
    let container: FilePath
    let configurations: [String]
    let projects: [String]
    let products: [String: [String]]
    let buildFiles: [String]
    let built: Built
    let references: [Reference]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func analysis(_ container: FilePath, _ decoded: XCSchema.Project) throws(AnalyzerError) -> Analysis {
    let root = container.removingLastComponent()
    let tree = Tree(decoded.topLevelReferences, root: root)
    let locals = decoded.packages.compactMap { (package: XCSchema.SwiftPackage) -> (identity: String?, path: String)? in
        switch package.location {
        case .local(let local): (FilePath(local.path).lastComponent?.string.lowercased(), joined(root, local.path).string)
        case .remote: nil
        }
    }
    let targets = decoded.targets.map(\.commonProperties)
    let linked: [String?: [XCSchema.SwiftPackageProductReference]] = Dictionary(
        grouping: targets.flatMap { (target: XCSchema.CommonTargetProperties) -> [XCSchema.SwiftPackageProductReference] in
            target.packageProductTargetMembers.map(\.packageProduct)
                + target.dependencies.compactMap { (dependency: XCSchema.TargetDependency) -> XCSchema.SwiftPackageProductReference? in
                    switch dependency {
                    case .package(let product, _): product
                    case .localTarget, .remoteTarget: nil
                    }
                }
        }
    ) { product in product.package?.packageName.lowercased() }
    let configurations = decoded.configurations.map(\.name.rawValue)
    let based = { (configurations: [XCSchema.Configuration], owner: String) throws(AnalyzerError) -> [String: [Source]] in
        Dictionary(
            try configurations.map { (configuration: XCSchema.Configuration) throws(AnalyzerError) in
                (
                    configuration.name.rawValue,
                    try configuration.file.map { (file: XCSchema.GroupTreeAnchoredReference) throws(AnalyzerError) in
                        try included(tree.path(of: file), owner: owner, setting: "baseConfigurationReference")
                    } ?? []
                )
            }
        ) { first, _ in first }
    }
    let project = try based(decoded.configurations, "project")
    let projectLayers = project.mapValues { sources in sources.flatMap(\.assignments) }
    let projectAssignments = assignments(decoded.buildSettings)
    let evaluated = try targets.map { (target: XCSchema.CommonTargetProperties) throws(AnalyzerError) in
        let owner = "target \(target.name)"
        let specialized = try based(target.specializedConfigurations, owner)
        let targetAssignments = assignments(target.buildSettings)
        let configured = try configurations.map { (configuration: String) throws(AnalyzerError) in
            let settings = Settings(
                layers: [projectLayers[configuration, default: []], projectAssignments, specialized[configuration, default: []].flatMap(\.assignments), targetAssignments], container: container,
                target: target.name, configuration: configuration)
            let located = Resolved.allCases.compactMap { (kind: Resolved) -> (kind: Resolved, reference: Reference)? in
                switch settings.resolved(kind.rawValue) {
                case nil, .some(""): nil
                case .some(let value): (kind, Reference(owner: owner, setting: kind.rawValue, path: value.map { at in joined(root, at) }))
                }
            }
            let installed: (String, String?)? =
                target.productTypeID == application && settings.resolved(skipInstall) != enabled
                ? (configuration, try feedURL(settings, infoPlist: located.first { input in input.kind == .infoPlist }?.reference.path)) : nil
            return (installed: installed, references: located.map(\.reference))
        }
        return (
            id: target.objectID.rawValue, installed: Dictionary(configured.compactMap(\.installed)) { first, _ in first },
            references: specialized.values.joined().map(\.reference) + configured.flatMap(\.references)
        )
    }
    let remotes =
        targets.flatMap { target in
            target.dependencies.compactMap { (dependency: XCSchema.TargetDependency) -> FilePath? in
                switch dependency {
                case .remoteTarget(let remote, _): tree.node(of: remote.project).flatMap(\.path)
                case .localTarget, .package: nil
                }
            }
        } + decoded.importedProducts.compactMap { product in tree.node(of: product.project).flatMap(\.path) }
    return Analysis(
        container: container, configurations: configurations, projects: Set(remotes.map(\.string) + locals.map(\.path)).sorted(),
        products: Dictionary(locals.map { local in (local.path, Set(linked[local.identity, default: []].map(\.productName)).sorted()) }) { first, second in Set(first + second).sorted() },
        buildFiles: Set(tree.built.map(\.string)).sorted(),
        built: Built(configuration: decoded.defaultConfigurationName.rawValue, products: Dictionary(evaluated.map { held in (held.id, held.installed) }) { first, _ in first }),
        references: project.values.joined().map(\.reference) + evaluated.flatMap(\.references))
}

private func feedURL(_ settings: Settings, infoPlist: FilePath?) throws(AnalyzerError) -> String? {
    let declared = try infoPlist.flatMap { (file: FilePath) throws(AnalyzerError) -> (FilePath, String)? in
        let data: Data? = try exists(file) ? read(file) : nil
        return try data.flatMap { (data: Data) throws(AnalyzerError) -> (FilePath, String)? in
            try AnalyzerError.catching(as: { error in .undecodable(.file(file), .value(DecodingError(bridging: error))) }) { try PropertyListDecoder().decode(Updates.self, from: data) }.feed.map {
                feed in (file, feed)
            }
        }
    }
    return switch declared {
    case (let file, let feed)? where !feed.isEmpty:
        switch settings.expand(feed) {
        case let expanded? where !expanded.isEmpty: expanded
        case .some, nil: throw .unresolved(.file(file), setting: feedKey)
        }
    case .some, nil:
        switch settings.resolved(infoPlistFeedSetting) {
        case nil, .some(.some("")): nil
        case .some(.some(let resolved)): resolved
        case .some(nil): throw .unresolved(.setting(infoPlistFeedSetting), setting: feedKey)
        }
    }
}

func project(_ analysis: Analysis, built: [String: Built]) throws(AnalyzerError) -> Container {
    let declared = try schemes(in: analysis.container, built: built)
    let references = analysis.references + declared.flatMap(\.references)
    return try checked(
        Container(
            path: analysis.container.string, schemes: declared.map(\.scheme), configurations: analysis.configurations, inputs: Set(references.compactMap(\.path).map(\.string)).sorted(),
            projects: analysis.projects, products: analysis.products, buildFiles: analysis.buildFiles), references)
}

func decoded(_ container: FilePath) throws(AnalyzerError) -> XCSchema.Project {
    let data = try read(container.appending("project.xcproj"))
    return try AnalyzerError.catching(as: { error in .undecodable(.file(container), .project(error as NSError)) }, { try XCSchema.Project(jsonRepresentation: data) })
}

func versioned(_ data: Data, to version: String?) throws(AnalyzerError) -> XCSchema.Project {
    let (project, written) = try AnalyzerError.catching(
        as: { error in .undecodable(.standardInput, .project(error as NSError)) },
        {
            let project = try XCSchema.Project(jsonRepresentation: data)
            return (project, try project.jsonRepresentation())
        })
    switch version {
    case nil: return project
    case let version? where written == data:
        var held = project
        held.buildSettings[marketingSetting] = .string(version)
        return held
    case .some: throw .rewrittenInput
    }
}

extension XCSchema.BuildSetting {
    var text: String? {
        switch self {
        case .string(let value): value
        case .array: nil
        }
    }
}
