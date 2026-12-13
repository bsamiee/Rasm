import ArgumentParser
import Foundation
import System
import XcodeProjectFormat

// --- [OPERATIONS] ----------------------------------------------------------------------

func report(_ containers: [FilePath]) -> Report {
    let distinct: [FilePath] = Set(containers.map { container in container.lexicallyNormalized() }).sorted { left, right in left.string < right.string }
    let formats = Dictionary(grouping: distinct) { container in container.extension.flatMap(ContainerFormat.init(rawValue:)) }
    let projects = formats[.xcodeproj, default: []].map { container in (container, Result { () throws(AnalyzerError) in try analysis(container, decoded(container)) }) }
    let built = Dictionary(uniqueKeysWithValues: projects.compactMap { container, result in (try? result.get()).map { held in (container.string, held.built) } })
    let outcomes =
        projects.map { container, result in (container, Result { () throws(AnalyzerError) in try project(result.get(), built: built) }) }
        + formats[.xcworkspace, default: []].map { container in (container, Result { () throws(AnalyzerError) in try workspace(container, built: built) }) }
    return Report(
        containers: outcomes.compactMap { _, outcome in try? outcome.get() },
        failures: Dictionary(
            uniqueKeysWithValues: outcomes.compactMap { container, outcome in
                switch outcome {
                case .failure(let error): (container.string, error.localizedDescription)
                case .success: nil
                }
            }))
}

func encoded(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(value)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct Analyzer: ParsableCommand {
    static let configuration: CommandConfiguration = .init(
        commandName: "nx-swift-analyzer", abstract: "Reads Xcode projects, workspaces, and schemes for @rasm/nx-swift", subcommands: [Analyze.self, Version.self])
}

struct Analyze: ParsableCommand {
    static let configuration: CommandConfiguration = .init(abstract: "Reports the containers of the given project.xcproj and contents.xcworkspacedata files")

    @Argument(transform: { file in FilePath(file).removingLastComponent() }) var containers: [FilePath]

    func run() throws { try FileDescriptor.standardOutput.writeAll(encoded(report(containers))) }
}

struct Version: ParsableCommand {
    static let configuration: CommandConfiguration = .init(abstract: "Reports the project.xcproj on stdin and its MARKETING_VERSION, the given version set in both")

    @Option var marketingVersion: String?

    func run() throws {
        let next =
            switch try FileHandle.standardInput.readToEnd() {
            case let data? where !data.isEmpty: try versioned(data, to: marketingVersion)
            case .some, nil: throw AnalyzerError(subject: "standard input", reason: .empty)
            }
        let project =
            switch String(validating: try next.jsonRepresentation(), as: UTF8.self) {
            case let text?: text
            case nil: throw CocoaError(.fileWriteInapplicableStringEncoding)
            }
        try FileDescriptor.standardOutput.writeAll(encoded(Versioned(version: next.buildSettings[marketingSetting]?.text, project: project)))
    }
}

Analyzer.main()
