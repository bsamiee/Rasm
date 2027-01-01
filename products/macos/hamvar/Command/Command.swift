public import ArgumentParser
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import HamvarMeasurements
internal import Hosting
internal import JSONRPC
internal import Pointer

// --- [COMMANDS] ------------------------------------------------------------------------

public struct Command: AsyncParsableCommand, Sendable {
    public static let configuration = CommandConfiguration(
        commandName: "hamvar", abstract: "Measure input from devices through applications.", subcommands: [Read.self, Capture.self, Drive.self, Replay.self, Probe.self, Verify.self, Fit.self])

    public init() {}

    private struct Read: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Read a device, model, host, display or saved run.")
        @Argument(help: "Device name, identity or saved record.") var id: String?

        func run() async throws(any Error) { try await Command.submit(.read(id: id)) }
    }

    private struct Capture: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Record pointing reports and the three Quartz stages.")
        @Option(help: "Duration in seconds.") var seconds: Double

        func run() async throws(any Error) { try await Command.submit(.capture(seconds: seconds)) }
    }

    private struct Drive: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Drive timed motion or key reports through a virtual device.")
        @Argument(help: "JSON motion or keys plan.", completion: .file(extensions: ["json"]), transform: Command.load) var plan: Experiment.Drive

        func run() async throws(any Error) { try await Command.submit(.drive(plan: plan)) }
    }

    private struct Replay: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Measure a scroll stream and its mirror in one running browser.")
        @Argument(help: "Saved run ID or JSON array of Quartz scroll events with nanosecond timestamps.") var stream: String
        @Option(help: "Browser name or bundle identifier.") var to: String
        @Option(help: "Quartz stage for saved runs. Defaults to annotated.", transform: Experiment.Stage.init(argument:)) var stage: Experiment.Stage?
        @Option(help: "Device ID for saved runs.", transform: UUID.init(argument:)) var device: UUID?

        func run() async throws(any Error) {
            let source: Experiment.Stream =
                switch UUID(uuidString: stream) {
                case let id?: .capture(id, stage: stage ?? .annotated, device: device)
                case nil where stage == nil && device == nil: try .recording(Command.load(stream), name: URL(filePath: stream).lastPathComponent)
                case nil: throw ValidationError("Device and stage selection require a saved run ID.")
                }
            try await Command.submit(.replay(source, to: to))
        }
    }

    private struct Probe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Apply one filter setting, read back its effect and restore it.")
        @Argument(help: "Filter to probe.", transform: Experiment.Route.init(argument:)) var route: Experiment.Route
        @Option(help: "Target device ID. Defaults to the active device.", transform: UUID.init(argument:)) var device: UUID?
        @Option(help: "Acceleration index.") var index: Double?
        @Option(help: "JSON parametric curve.", completion: .file(extensions: ["json"]), transform: Command.load) var curve: ParametricCurve?

        func run() async throws(any Error) {
            try ValidationError.require(index != nil || curve != nil, ValidationError("Choose an index or a curve."))
            try await Command.submit(.probe(route: route, device: device, index: index, curve: curve))
        }
    }

    private struct Verify: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Compare measured travel with the captured transfers offline.")
        @Argument(help: "One run ID. Defaults to all recorded runs.", transform: UUID.init(argument:)) var runID: UUID?

        func run() async throws(any Error) {
            try await Command.offline { archive in
                let runs = try runID.map { [$0] } ?? archive.runs()
                try Archive.MeasurementError.require(!runs.isEmpty, .missing("recorded runs"))
                let outcomes = try runs.map { id in
                    try Task.checkCancellation()
                    do { return try archive.read(id).verify() } catch is CancellationError { throw CancellationError() } catch {
                        print("run: \(id.uuidString)\tfailure: \(error.localizedDescription)")
                        return false
                    }
                }
                try ExitCode.require(outcomes.allSatisfy(\.self), .failure)
            }
        }
    }

    private struct Fit: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Fit a custom curve to a recorded transfer offline.")
        @Argument(help: "Tracking or scrolling.", transform: Experiment.Route.init(argument:)) var relation: Experiment.Route
        @Option(help: "Run ID. Defaults to the latest recorded run.", transform: UUID.init(argument:)) var runID: UUID?
        @Option(help: "Device ID when several transfers were recorded.", transform: UUID.init(argument:)) var device: UUID?

        func run() async throws(any Error) {
            try await Command.offline { archive in
                let id = try Archive.MeasurementError.require(runID ?? archive.runs().last, or: .missing("recorded runs"))
                try archive.read(id).fit(relation, device: device)
            }
        }
    }

    // --- [DISPATCH]

    private static var archive: Archive {
        get throws(any Error) {
            let executable = Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])
            let directories = sequence(first: try executable.canonical()) { url in url.pathComponents.count > 1 ? url.deletingLastPathComponent() : nil }
            let enclosing = directories.first { $0.pathExtension == "app" }.flatMap(Bundle.init(url:))
            let bundle = try ValidationError.require(enclosing, or: ValidationError("Run the command from its enclosing app bundle."))
            return Archive(state: AppIdentity(configuration: .bundle(bundle)).state)
        }
    }

    private static func load<Value: Codable & Sendable>(_ path: String) throws(any Error) -> Value {
        try ValidationError.require(JSONFile<Value>(URL(filePath: path)).read(), or: ValidationError("No file at \(path)."))
    }

    private static func offline(_ analyze: @escaping @Sendable (Archive) throws(any Error) -> Void) async throws(any Error) {
        try await Task.withDeadline(in: Experiment.limit, clock: ContinuousClock(), or: Archive.MeasurementError.limit) { () async throws(any Error) in try analyze(archive) }
    }

    private static func submit(_ operation: Experiment) async throws(any Error) {
        let connection = try Connection(to: .socket(archive.socket), options: .init(timeout: Experiment.limit, clock: ContinuousClock()))
        let report = try await connection.run { client async throws(JSONRPCError) in try await client.request(Experiment.Request.method, .init(operation: operation)) }
        let status = report.clean.map { "clean: \($0 ? "yes" : "no")" }
        let failures = report.failures.map { "failure: \($0)" }
        print((report.lines + failures + [status].compactMap(\.self)).joined(separator: "\n"))
        try ExitCode.require(report.clean != false && failures.isEmpty, .failure)
    }
}

// --- [ARGUMENTS] -----------------------------------------------------------------------

extension RawRepresentable where Self: CaseIterable, RawValue == String {
    fileprivate init(argument: String) throws(ValidationError) {
        self = try ValidationError.require(Self(rawValue: argument), or: ValidationError("Choose \(Self.allCases.map(\.rawValue).joined(separator: ", "))."))
    }
}

extension UUID { fileprivate init(argument: String) throws(ValidationError) { self = try ValidationError.require(UUID(uuidString: argument), or: ValidationError("Expected a UUID.")) } }
