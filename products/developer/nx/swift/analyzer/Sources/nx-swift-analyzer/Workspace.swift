import Foundation
import System

// --- [TYPES] ---------------------------------------------------------------------------

private enum BuildFor: String {
    case running = "buildForRunning"
    case analyzing = "buildForAnalyzing"
    case testing = "buildForTesting"
    case archiving = "buildForArchiving"
}

// --- [MODELS] --------------------------------------------------------------------------

private struct PlannedTests: Decodable {
    struct Target: Decodable {
        let containerPath: String
        let identifier: String
    }

    struct Entry: Decodable {
        let target: Target
        let enabled: Bool?
    }

    let testTargets: [Entry]?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func document(_ path: FilePath) throws(AnalyzerError) -> XMLDocument {
    let data = try read(path)
    do { return try XMLDocument(data: data) } catch { throw AnalyzerError(subject: path.string, reason: .undecodable(error as NSError)) }
}

private func nodes(_ xpath: String, in document: XMLDocument, at path: FilePath) throws(AnalyzerError) -> [XMLNode] {
    do { return try document.nodes(forXPath: xpath) } catch { throw AnalyzerError(subject: path.string, reason: .undecodable(error as NSError)) }
}

private func values(_ xpath: String, in document: XMLDocument, at path: FilePath) throws(AnalyzerError) -> [String] { try nodes(xpath, in: document, at: path).compactMap(\.stringValue) }

func schemes(in container: FilePath, built: [String: Built]) throws(AnalyzerError) -> [(scheme: Scheme, references: [Reference])] {
    let shared = container.appending("xcshareddata/xcschemes")
    let entries: [String]
    do { entries = exists(shared) ? try FileManager.default.contentsOfDirectory(atPath: shared.string) : [] } catch {
        throw AnalyzerError(subject: shared.string, reason: .unreadable(error as NSError))
    }
    return try entries.filter { entry in FilePath(entry).extension == "xcscheme" }.sorted().map { (entry: String) throws(AnalyzerError) in
        let file = shared.appending(entry)
        let parsed = try document(file)
        let place: (String) -> FilePath = { reference in joined(container.removingLastComponent(), String(reference.trimmingPrefix("\(WorkspaceLocation.container.rawValue):"))) }
        let buildable: (XMLNode) -> Buildable? = { node in
            (node as? XMLElement).flatMap { element in
                switch (element.attribute(forName: "ReferencedContainer")?.stringValue, element.attribute(forName: "BlueprintIdentifier")?.stringValue) {
                case let (reference?, target?): Buildable(container: place(reference).string, target: target)
                default: nil
                }
            }
        }
        let entries = "/Scheme/BuildAction/BuildActionEntries/BuildActionEntry"
        let buildables = try nodes("\(entries)/BuildableReference", in: parsed, at: file).compactMap(buildable)
        let selected = { (flag: BuildFor) throws(AnalyzerError) in
            try nodes("\(entries)[@\(flag.rawValue)='\(enabled)']/BuildableReference", in: parsed, at: file).compactMap(buildable)
        }
        let plans = try values("//TestAction/TestPlans/TestPlanReference/@reference", in: parsed, at: file).map(place)
        let primary = Set(try values("//TestAction/TestPlans/TestPlanReference[@default='YES']/@reference", in: parsed, at: file).map(place))
        let testables = try nodes("/Scheme/TestAction/Testables/TestableReference[not(@skipped='YES')]/BuildableReference", in: parsed, at: file).compactMap(buildable)
        let testing = try plans.filter(exists).map { (plan: FilePath) throws(AnalyzerError) -> [Buildable] in
            let data = try read(plan)
            let decoded: PlannedTests
            do { decoded = try JSONDecoder().decode(PlannedTests.self, from: data) } catch { throw AnalyzerError(subject: plan.string, reason: .undecodable(error as NSError)) }
            return (decoded.testTargets ?? []).filter { entry in entry.enabled != false }.map { entry in
                Buildable(container: place(entry.target.containerPath).string, target: entry.target.identifier)
            }
        }
        let launch = try values("/Scheme/LaunchAction/@buildConfiguration", in: parsed, at: file).first
        let archiving = try selected(.archiving)
        let archived = archiving.compactMap { entry in built[entry.container].map { project in (target: entry.target, project: project) } }
        let configuration = try values("/Scheme/ArchiveAction/@buildConfiguration", in: parsed, at: file).first ?? archived.first?.project.configuration
        let archive = configuration.flatMap { chosen in
            let feeds = archived.compactMap { target, project in project.products[target]?[chosen] }
            return feeds.isEmpty ? nil : Archive(configuration: chosen, feed: feeds.compactMap(\.self).first)
        }
        let name = file.stem ?? entry
        let missing = buildables.compactMap { entry in
            built[entry.container].flatMap { project in
                project.products[entry.target] == nil ? Reference(owner: "scheme \(name)", setting: "BlueprintIdentifier \(entry.target) in \(entry.container)", path: nil) : nil
            }
        }
        return (
            Scheme(
                name: name, file: file.string, containers: buildables.map(\.container),
                actions: Actions(build: try selected(.running), analyze: try selected(.analyzing), test: try selected(.testing) + testables + testing.joined(), archive: archiving),
                plans: plans.compactMap { plan in plan.stem.map { stem in TestPlan(name: stem, default: primary.contains(plan)) } },
                tests: !plans.isEmpty || !testables.isEmpty, launch: launch, archive: archive),
            plans.map { plan in Reference(owner: "scheme \(name)", setting: "TestPlanReference", path: plan) } + missing
        )
    }
}

func members(of element: XMLElement, group: FilePath, root: FilePath) -> [FilePath] {
    (element.children ?? []).compactMap { node in node as? XMLElement }.flatMap { (child: XMLElement) -> [FilePath] in
        let (location, path) =
            child.attribute(forName: "location")?.stringValue.map { text in text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false) }.map { parts in
                (WorkspaceLocation(rawValue: String(parts[0])), parts.dropFirst().joined())
            } ?? (.group, "")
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
            path: container.string, schemes: declared.map(\.scheme), configurations: [], inputs: Set(references.compactMap(\.path).map(\.string)).sorted(),
            projects: Set(listed.map(\.string)).sorted(), products: [:], buildFiles: []),
        references + listed.map { member in Reference(owner: "workspace", setting: WorkspaceElement.fileReference.rawValue, path: member) })
}
