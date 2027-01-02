private import Applications
public import ArgumentParser
public import Automation
private import Concurrency
private import Encoding
private import Files
public import Foundation
private import Host
private import Hosting
public import InputMapping
public import JSONRPC
public import Pointer
private import UniformTypeIdentifiers

// --- [TYPES] ------------------------------------------------------------------------

public struct Command: AsyncParsableCommand, Sendable {
    public static let configuration = CommandConfiguration(
        commandName: ProcessInfo.processInfo.processName, abstract: message("Measure input from devices through applications."),
        subcommands: [Read.self, Capture.self, Drive.self, Replay.self, Probe.self, Verify.self, Fit.self])

    public init() {}

    public static let mappings: RemoteMethod<MappingCommand.Operation, [String]> = "mappings"

    public static func launch() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case let flag? where MappingCommand.recognizes(flag): do { try await run(MappingCommand(arguments)) } catch { exit(withError: error) }
        default: await main()
        }
    }

    private static func run(_ command: MappingCommand) async throws(any Error) {
        func remote(_ operation: MappingCommand.Operation) async throws(any Error) {
            let lines = try await mappings.call(operation, over: .socket(state.appending(component: mappings.name)))
            lines.forEach { print($0) }
        }
        switch command.operation {
        case .help: print(helpMessage(), MappingCommand.help, separator: "\n")
        case .version, .versionNumber:
            let installed = try await Installation.current()
            let version = try ValidationError.require(installed.version, or: ValidationError(message("Missing application version.")))
            print(try command.operation == .version ? version : String(MappingCommand.versionNumber(version)))
        case .lint, .format, .evaluate, .render: try command.fileOutput()?.forEach { print($0) }
        case .stream: try await FileHandle.standardInput.bytes.lines.forEach { line in try await remote(.assign(MappingCommand.variables(in: line))) }
        case .watch(let interval):
            try ValidationError.require(interval > .zero, ValidationError(message("Use a positive watch interval.")))
            let ticks = AsyncStream<Void>(unfolding: {
                do { try await Task.sleep(for: interval) } catch { return nil }
                return ()
            })
            try await remote(.multitouch)
            try await ticks.forEach { try await remote(.multitouch) }
        case .select, .current, .profiles, .devices, .systemVariables, .multitouch, .assign, .publish, .remove, .guidance: try await remote(command.operation)
        }
    }

    private struct Read: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: message("Read live and saved measurements."))
        @Option(help: .init(message("Select a device by identifier."))) var device: UUID?
        @Option(help: .init(message("Select devices by name."))) var name: String?
        @Option(help: .init(message("Select a display by identifier."))) var display: UUID?
        @Option(help: .init(message("Select a saved run by identifier."))) var runID: UUID?
        @Option(help: .init(message("Specify the model’s vendor number."))) var vendor: UInt32?
        @Option(help: .init(message("Specify the model’s product number."))) var product: UInt32?
        @Flag(help: .init(message("Read measurements for this Mac."))) var host = false
        @Flag(help: .init(message("Read the user’s input distributions."))) var person = false

        private var query: InputArchive.Query?

        mutating func validate() throws(any Error) {
            let model = DeviceModel.Identifier(vendorID: vendor, productID: product)
            try ValidationError.require(model != nil || (vendor == nil && product == nil), ValidationError(message("Specify both vendor and product numbers.")))
            let selections: [InputArchive.Query?] = [
                device.map { .device($0) }, name.map { .name($0) }, display.map { .display($0) }, runID.map { .run($0) }, model.map { .model($0) }, host ? .host : nil, person ? .person : nil
            ]
            let queries = selections.compactMap(\.self)
            try ValidationError.require(queries.count <= 1, ValidationError(message("Select a single subject to read.")))
            query = queries.first
        }

        func run() async throws(any Error) { try await Command.submit(.read(query ?? .all)) }
    }

    private struct Capture: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: message("Record pointing reports and Quartz events."))
        @Option(help: .init(message("Specify the capture duration in seconds."))) var seconds: Double

        func validate() throws(any Error) { try InputCapture.Failure.require(seconds > 0 && seconds < Experiment.budget / .seconds(1), .timeLimit) }

        func run() async throws(any Error) { try await Command.submit(.capture(.seconds(seconds))) }
    }

    private struct Drive: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: message("Send timed motion or key reports through a virtual device."))
        @Argument(help: .init(message("Specify a JSON motion or keyboard plan.")), completion: Command.json, transform: Command.load) var plan: Experiment.Drive

        func run() async throws(any Error) { try await Command.submit(.drive(plan)) }
    }

    private struct Replay: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: message("Measure a scroll stream and its mirror in an offscreen scroll view."))
        @Option(help: .init(message("Select a saved run by identifier."))) var runID: UUID?
        @Option(help: .init(message("Read a JSON array of timestamped Quartz scroll events.")), completion: Command.json, transform: { URL(filePath: $0) }) var file: URL?
        @Option(help: .init(message("Select the Quartz stage for a saved run."))) var stage: InputCapture.Stage?
        @Option(help: .init(message("Select a device by identifier."))) var device: UUID?

        private var operation: Experiment?

        mutating func validate() throws(any Error) {
            let source: Experiment.Stream<Experiment.File> =
                switch (runID, file) {
                case (let id?, nil): .capture(id, stage: stage ?? .annotated, device: device)
                case (nil, let file?) where stage == nil && device == nil: try .recording(.init(url: file, events: Command.read(file)))
                default: throw ValidationError(message("Choose one saved run or one file. Stage and device options only apply to saved runs."))
                }
            operation = .replay(source)
        }

        func run() async throws(any Error) { try await Command.submit(InputCapture.Failure.require(operation, or: .invalidStream)) }
    }

    private struct Filter: ParsableArguments {
        @Argument(help: .init(message("Select tracking or scrolling."))) var subject: PointerFilter.Subject
        @Option(help: .init(message("Select a device by identifier."))) var device: UUID?
        @Option(help: .init(message("Select the wheel axis."))) var axis: WheelEvent.Axis?

        func validate() throws(any Error) { try ValidationError.require(subject == .scrolling || axis == nil, ValidationError(message("Wheel axes apply only to scrolling."))) }
    }

    private struct Probe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: message("Apply a filter setting, read back its effect and restore it."))
        @OptionGroup var filter: Filter
        @Option(help: .init(message("Set the acceleration index."))) var index: Double?
        @Option(help: .init(message("Read a parametric curve from a JSON file.")), completion: Command.json, transform: Command.load) var curve: ParametricCurve?

        func validate() throws(any Error) { try ValidationError.require(index != nil || curve != nil, ValidationError(message("Choose an index or a curve."))) }

        func run() async throws(any Error) { try await Command.submit(.probe(filter.subject, axis: filter.axis ?? .vertical, device: filter.device, index: index, curve: curve)) }
    }

    private struct Verify: AsyncParsableCommand {
        private struct Failure: Encodable {
            let run: UUID
            let message: String
        }

        static let configuration = CommandConfiguration(abstract: message("Compare measured travel with captured transfers offline."))
        @Argument(help: .init(message("Specify a run identifier or omit it to verify every run."))) var runID: UUID?

        func run() async throws(any Error) {
            try await Command.offline { archive in
                let runs = try runID.map { [$0] } ?? archive.runs()
                try InputCapture.Failure.require(!runs.isEmpty, .missingRuns)
                let verified = try runs.map { id in
                    try Task.checkCancellation()
                    do throws(MeasurementError) {
                        let summary = try archive.read(id).summarize(stages: [.hid], matching: archive.tolerance, verifying: Experiment.tolerance)
                        try Command.emit(summary)
                        return summary.isVerified
                    } catch .cancelled { throw MeasurementError.cancelled } catch {
                        try Command.emit(Failure(run: id, message: error.localizedDescription))
                        return false
                    }
                }
                try ExitCode.require(verified.allSatisfy(\.self), .failure)
            }
        }
    }

    private struct Fit: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: message("Fit a custom curve to a recorded transfer offline."))
        @OptionGroup var filter: Filter
        @Option(help: .init(message("Specify a run identifier or omit it to use the latest run."))) var runID: UUID?

        func run() async throws(any Error) {
            try await Command.offline { archive in
                let id = try InputCapture.Failure.require(runID ?? archive.runs().last, or: .missingRuns)
                let fitted = try archive.read(id).fit(filter.subject, device: filter.device, axis: filter.axis)
                try Command.emit(fitted)
                try ExitCode.require(fitted.isComplete, .failure)
            }
        }
    }

    // --- [DISPATCH]

    private static let json = CompletionKind.file(extensions: UTType.json.preferredFilenameExtension.map { [$0] } ?? [])

    private static var state: URL { get async throws(ApplicationError) { try await AppIdentity(configuration: .init(identifier: Installation.current().identifier)).state } }

    private static func load<Value: Codable & Sendable>(_ path: String) throws(ValidationError) -> Value { try read(URL(filePath: path)) }

    private static func read<Value: Codable & Sendable>(_ url: URL) throws(ValidationError) -> Value {
        let value = try Result { () throws(FileError) in try CodableFile<Value>(url).read() }.mapError { ValidationError($0.localizedDescription) }.get()
        return try ValidationError.require(value, or: ValidationError(message("No file at \(url.path(percentEncoded: false)).")))
    }

    private static func offline(_ analyze: @escaping @Sendable (InputArchive) throws(any Error) -> Void) async throws(any Error) {
        try await Task.withDeadline(in: Experiment.configuration.timeout, clock: ContinuousClock(), or: InputCapture.Failure.timeLimit) { () async throws(any Error) in
            try await analyze(Experiment.archive(in: state))
        }
    }

    private static func submit(_ operation: Experiment) async throws(any Error) {
        let report = try await Experiment.method.call(operation, over: Experiment.transport(in: state), options: .init(timeout: Experiment.configuration.timeout, clock: ContinuousClock()))
        try emit(report)
        try ExitCode.require(report.succeeded, .failure)
    }

    private static func emit(_ result: some Encodable) throws(MeasurementError) { try MeasurementError.catching { print(try String(decoding: JSONEncoder().encode(result), as: UTF8.self)) } }
}

// --- [OPERATIONS] -----------------------------------------------------------------------

extension UUID: @retroactive ExpressibleByArgument { public init?(argument: String) { self.init(uuidString: argument) } }

extension InputCapture.Stage: @retroactive ExpressibleByArgument {}

extension PointerFilter.Subject: @retroactive ExpressibleByArgument {}

extension WheelEvent.Axis: @retroactive ExpressibleByArgument {}

private func message(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }
