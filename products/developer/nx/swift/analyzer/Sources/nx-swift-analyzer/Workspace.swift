import Foundation
import System

// --- [OPERATIONS] ----------------------------------------------------------------------

func document(_ path: FilePath) throws(AnalyzerError) -> XMLDocument {
    let data = try read(path)
    do {
        return try XMLDocument(data: data)
    } catch {
        throw AnalyzerError(subject: path.string, reason: .undecodable(error as NSError))
    }
}

private func nodes(_ xpath: String, in document: XMLDocument, at path: FilePath) throws(AnalyzerError) -> [XMLNode] {
    do {
        return try document.nodes(forXPath: xpath)
    } catch {
        throw AnalyzerError(subject: path.string, reason: .undecodable(error as NSError))
    }
}

private func values(_ xpath: String, in document: XMLDocument, at path: FilePath) throws(AnalyzerError) -> [String] {
    try nodes(xpath, in: document, at: path).compactMap(\.stringValue)
}

func schemes(in container: FilePath, built: [String: Built]) throws(AnalyzerError) -> [(scheme: Scheme, references: [Reference])] {
    let shared = container.appending("xcshareddata/xcschemes")
    let entries: [String]
    do {
        entries = exists(shared) ? try FileManager.default.contentsOfDirectory(atPath: shared.string) : []
    } catch {
        throw AnalyzerError(subject: shared.string, reason: .unreadable(error as NSError))
    }
    return try entries.filter { entry in FilePath(entry).extension == "xcscheme" }.sorted().map { (entry: String) throws(AnalyzerError) in
        let file = shared.appending(entry)
        let parsed = try document(file)
        let place: (String) -> FilePath = { reference in joined(container.removingLastComponent(), String(reference.trimmingPrefix("\(WorkspaceLocation.container.rawValue):"))) }
        let buildables = try nodes("//BuildAction//BuildableReference", in: parsed, at: file).compactMap { (node: XMLNode) -> (id: String?, owner: String, archiving: Bool)? in
            guard let element = node as? XMLElement, let owner = element.attribute(forName: "ReferencedContainer")?.stringValue else { return nil }
            let entry = element.parent as? XMLElement
            return (
                id: element.attribute(forName: "BlueprintIdentifier")?.stringValue,
                owner: place(owner).string,
                archiving: entry?.name == "BuildActionEntry" && entry?.attribute(forName: "buildForArchiving")?.stringValue == enabled,
            )
        }
        let plans = try values("//TestAction/TestPlans/TestPlanReference/@reference", in: parsed, at: file).map(place)
        let primary = Set(try values("//TestAction/TestPlans/TestPlanReference[@default='YES']/@reference", in: parsed, at: file).map(place))
        let testables = try values("//TestAction/Testables/TestableReference", in: parsed, at: file)
        let launch = try values("/Scheme/LaunchAction/@buildConfiguration", in: parsed, at: file).first
        let archived = buildables.compactMap { entry -> (id: String, built: Built)? in
            guard entry.archiving, let id = entry.id, let held = built[entry.owner] else { return nil }
            return (id, held)
        }
        let configuration = try values("/Scheme/ArchiveAction/@buildConfiguration", in: parsed, at: file).first ?? archived.first?.built.configuration
        let archive = configuration.flatMap { chosen in
            let feeds = archived.compactMap { product in product.built.products[product.id]?[chosen] }
            return feeds.isEmpty ? nil : Archive(configuration: chosen, feed: feeds.compactMap(\.self).first)
        }
        let name = file.stem ?? entry
        let missing = buildables.compactMap { entry -> Reference? in
            guard let id = entry.id, let held = built[entry.owner], held.products[id] == nil else { return nil }
            return Reference(owner: "scheme \(name)", setting: "BlueprintIdentifier \(id) in \(entry.owner)", path: nil)
        }
        return (
            Scheme(
                name: name,
                containers: buildables.map(\.owner),
                plans: plans.compactMap { plan in plan.stem.map { stem in TestPlan(name: stem, default: primary.contains(plan)) } },
                tests: !plans.isEmpty || !testables.isEmpty,
                launch: launch,
                archive: archive,
            ),
            plans.map { plan in Reference(owner: "scheme \(name)", setting: "TestPlanReference", path: plan) } + missing,
        )
    }
}

func members(of element: XMLElement, group: FilePath, root: FilePath) -> [FilePath] {
    (element.children ?? []).compactMap { node in node as? XMLElement }.flatMap { (child: XMLElement) -> [FilePath] in
        let (location, path) =
            child.attribute(forName: "location")?.stringValue.map { text in text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false) }
            .map { parts in (WorkspaceLocation(rawValue: String(parts[0])), parts.dropFirst().joined()) } ?? (.group, "")
        let place: FilePath? =
            switch location {
                case .group: joined(group, path)
                case .container: joined(root, path)
                case .absolute: FilePath(path)
                case nil: nil
            }
        return switch (child.name.flatMap(WorkspaceElement.init(rawValue:)), place) {
            case (.group, let folder?): members(of: child, group: folder, root: root)
            case (.fileReference, let file?): [file]
            default: []
        }
    }
}

func workspace(_ container: FilePath, built: [String: Built]) throws(AnalyzerError) -> Container {
    let root = container.removingLastComponent()
    let listed = try document(container.appending("contents.xcworkspacedata")).rootElement().map { element in members(of: element, group: root, root: root) } ?? []
    let declared = try schemes(in: container, built: built)
    let references = declared.flatMap(\.references)
    return try checked(
        Container(
            path: container.string,
            schemes: declared.map(\.scheme),
            configurations: [],
            inputs: Set(references.compactMap(\.path).map(\.string)).sorted(),
            projects: Set(listed.map(\.string)).sorted(),
            products: [:],
            buildFiles: [],
        ),
        references + listed.map { member in Reference(owner: "workspace", setting: WorkspaceElement.fileReference.rawValue, path: member) },
    )
}
