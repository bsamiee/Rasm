import ArgumentParser
import Foundation
import System
import XcodeProjectFormat

// --- [OPERATIONS] ----------------------------------------------------------------------

func report(_ containers: [FilePath]) -> Report {
    let distinct: [FilePath] = Set(containers.map { container in container.lexicallyNormalized() }).sorted { left, right in left.string < right.string }
    let formats = Dictionary(grouping: distinct) { container in container.extension.flatMap(ContainerFormat.init(rawValue:)) }
    let projects = formats[.xcodeproj, default: []]
        .map { container in (container, Result { () throws(AnalyzerError) in try analysis(container, decoded(container)) }) }
    let built = Dictionary(uniqueKeysWithValues: projects.compactMap { container, result in (try? result.get()).map { held in (container.string, held.built) } })
    let outcomes =
        projects.map { container, result in (container, Result { () throws(AnalyzerError) in try project(result.get(), built: built) }) }
        + formats[.xcworkspace, default: []]
        .map { container in (container, Result { () throws(AnalyzerError) in try workspace(container, built: built) }) }
    return Report(
        containers: outcomes.compactMap { _, outcome in try? outcome.get() },
        failures: Dictionary(
            uniqueKeysWithValues: outcomes.compactMap { container, outcome in if case .failure(let error) = outcome { (container.string, error.localizedDescription) } else { nil } }
        ),
    )
}

func encoded(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(value)
}

func readAll(_ descriptor: FileDescriptor) throws -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = try buffer.withUnsafeMutableBytes { raw in
            try unsafe descriptor.read(into: raw)
        }
        guard count > 0 else { return result }
        result.append(contentsOf: buffer[..<count])
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct Analyzer: ParsableCommand {
    static let configuration: CommandConfiguration = .init(
        commandName: "nx-swift-analyzer",
        abstract: "Reads Xcode projects, workspaces, and schemes for @rasm/nx-swift",
        subcommands: [Analyze.self, Version.self],
    )
}

struct Analyze: ParsableCommand {
    static let configuration: CommandConfiguration = .init(abstract: "Reports the containers of the given project.xcproj and contents.xcworkspacedata files")

    @Argument(transform: { file in FilePath(file).removingLastComponent() })
    var containers: [FilePath]

    func run() throws {
        try FileDescriptor.standardOutput.writeAll(encoded(report(containers)))
    }
}

struct Version: ParsableCommand {
    static let configuration: CommandConfiguration = .init(abstract: "Reports the project.xcproj on stdin and its MARKETING_VERSION, the given version set in both")

    @Option
    var marketingVersion: String?

    func run() throws {
        let data = try readAll(FileDescriptor.standardInput)
        guard !data.isEmpty else { throw AnalyzerError(subject: "standard input", reason: .empty) }
        let next = try versioned(data, to: marketingVersion)
        guard let project = String(validating: try next.jsonRepresentation(), as: UTF8.self) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        try FileDescriptor.standardOutput.writeAll(encoded(Versioned(version: next.buildSettings[marketingSetting]?.text, project: project)))
    }
}

Analyzer.main()
