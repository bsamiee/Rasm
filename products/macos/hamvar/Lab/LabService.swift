internal import Algorithms
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import HamvarMeasurements
internal import Hosting
internal import IdentifiedCollections
internal import JSONRPC
internal import Pointer
internal import Processes
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

final class LabService {
    private let archive = Archive(state: AppIdentity.current.state)
    private var busy = false

    func run(in session: Session) async {
        do {
            try archive.socket.deletingLastPathComponent().createDirectory()
            let configuration = JSONRPC::Server.Configuration(timeout: Experiment.limit, maxConcurrentCalls: 1)
            try await JSONRPC::Server(on: .socket(archive.socket), configuration: configuration, clock: ContinuousClock()) { [self] (method: Experiment.Method) async throws(any Error) in
                switch method {
                case .measure(let operation): try await .value(measure(operation, in: session))
                }
            }.run()
        } catch where Task.isCancelled {} catch { session.report(error) }
    }

    private func measure(_ operation: Experiment, in session: Session) async throws(any Error) -> Experiment.Report {
        try JSONRPCError.require(!busy, .atCapacity)
        busy = true
        defer { busy = false }
        return try await Task.withDeadline(in: Experiment.budget, clock: ContinuousClock(), or: Archive.MeasurementError.limit) { [self] () async throws(any Error) in
            try await perform(operation, in: session)
        }
    }

    private func perform(_ operation: Experiment, in session: Session) async throws(any Error) -> Experiment.Report {
        let run = UUID()
        let report: Experiment.Report
        switch operation {
        case .read(let id): return try await Experiment.Report(lines: read(id, in: session))
        case .capture(let seconds):
            let capture = try await session.motion.withSuspendedWrites { try await Capture.measure(in: session, id: run, seconds: seconds) }
            try await archive.record(capture)
            return try await capture.report()
        case .drive(let plan): report = try await session.motion.withSuspendedWrites { try await plan.drive() }
        case .replay(let stream, let target):
            let recording = try await archive.load(stream)
            let replay = Replay(events: recording.events, target: target, id: run)
            report = try await session.motion.withSuspendedWrites { try await replay.measure(stream: recording.source) }
        case .probe(let route, let id, let index, let curve):
            let key = try Archive.MeasurementError.require(id.map { Device.ID(rawValue: $0) } ?? session.motion.active, or: .unavailable)
            report = try await session.motion.withSuspendedWrites { [archive] in
                let reading = session.motion.readings[key]
                let filter = try Archive.MeasurementError.require(route == .tracking ? reading?.tracking : reading?.scrolling, or: .unavailable)
                return try await Self.probe(filter, index: index, curve: curve, device: key.rawValue, run: run, archive: archive)
            }
        }
        return .init(lines: ["run: \(run.uuidString)"] + report.lines, clean: report.clean, failures: report.failures)
    }

    // --- [RECORDS]

    private func read(_ query: String?, in session: Session) async throws(any Error) -> [String] {
        let host = Archive.host
        let key = query.map { UUID(uuidString: $0)?.uuidString ?? $0.lowercased() }
        let system = key == nil || key == host ? ["host: \(host)\tversion: \(ProcessInfo.processInfo.operatingSystemVersionString)\tsource: ProcessInfo"] : []
        let screens = Display.screens().compactMap { display -> (id: String, line: String)? in
            let id = display.uuid.uuidString
            let model = display.model.map { Instrument.model(vendor: $0.vendor, product: $0.product) }
            let size = display.reportedSizeMillimeters.map { "\($0.width) × \($0.height) mm" } ?? "unreported"
            let line = "display: \(id)\tmodel: \(model ?? "unreported")\tpoints: \(display.bounds.size)\tscale: \(display.effectiveScale)\tsize: \(size)\tsource: Display"
            return key == nil || key == id || key == model ? (id, line) : nil
        }
        let records = session.devices.all.filter { device in
            query.map { device.id.rawValue.uuidString == key || device.name.localizedCaseInsensitiveCompare($0) == .orderedSame || device.modelKey == key } ?? true
        }
        let readings = session.motion.readings
        let devices = records.flatMap { device -> [String] in
            let reading = readings[device.id]
            let deviceLine = "device: \(device.id.rawValue.uuidString)\tmodel: \(device.modelKey ?? "unreported")\tname: \(device.name)\tconnected: \(device.isConnected)"
            let batteries = device.batteries.map { "part: \($0.part)\tbattery: \($0.level)%\tobserved: \($0.date.ISO8601Format())" }
            let filters = [reading?.tracking, reading?.scrolling].compactMap(\.self).map { filter in
                let diagnostic = filter.diagnostic(along: .vertical)
                return "subject: \(filter.subject)\tservice: \(filter.serviceID)\talgorithm: \(diagnostic?.algorithm ?? "unknown")\tindex: \(filter.index.map { String($0) } ?? "unavailable")"
            }
            let sensor = reading?.calibration.map { ["dpi: \($0.dpi)\treport rate: \($0.reportRate.map { String($0) } ?? "unavailable")\tsource: device calibration"] } ?? []
            return [deviceLine] + batteries + filters + sensor
        }
        let identifiers = records.map { $0.id.rawValue.uuidString } + records.compactMap(\.modelKey)
        let keys = (system.isEmpty ? [] : [host]) + screens.map(\.id) + identifiers
        let history = try await Self.saved(key: key, matching: keys, in: archive)
        return system + screens.map(\.line) + devices + history
    }

    @concurrent private static func saved(key: String?, matching keys: [String], in archive: Archive) async throws(any Error) -> [String] {
        switch key {
        case let name? where keys.isEmpty:
            switch UUID(uuidString: name) {
            case let id? where try archive.runs().contains(id):
                let report = try await archive.read(id).report()
                return report.lines + report.failures + ["clean: \(report.clean == true)"]
            default: return try archive.record(named: name)
            }
        default: return try keys.uniqued().flatMap { try archive.history(for: $0) }
        }
    }

    // --- [FILTERS]

    @concurrent private static func probe(
        _ original: PointerFilter.Snapshot, index: Double?, curve: ParametricCurve?, device: UUID, run: UUID, archive: Archive
    ) async throws(any Error) -> Experiment.Report {
        let owners = try EventTap.installed().filter(\.enabled).map { tap in
            let name = ProcessInstance.name(of: tap.tappingProcess) ?? String(tap.tappingProcess)
            return "tap: \(tap.eventTapID)\tstage: \(tap.tapPoint.rawValue)\tclient: \(name)"
        }
        let filter = PointerFilter(serviceID: original.serviceID)
        let before = try filter.read(original.subject)
        let curves = try curve.map { parameters in
            let selected = try Archive.MeasurementError.require(index ?? before.index, or: .unavailable)
            return [(index: selected, parameters: try parameters.encoded())]
        }
        try Archive.MeasurementError.require(index != nil || curves != nil, .unavailable)
        try Task.checkCancellation()
        let started = Date.now
        let update = try filter.apply(.init(index: index, curves: curves), replacing: before)
        let restoration = Result { () throws(PointerError) in try filter.restore(update) }
        let rollback = restoration.map(\.fields)
        let fields = update.fields.map { field in
            let restored =
                switch rollback {
                case .success(let results): results.first { $0.address == field.address }
                case .failure: Optional<PointerFilter.Update.Field>.none
                }
            return RouteReading(field: field, rollback: restored, source: run)
        }
        try archive.record(fields, for: device)
        let log = await clients(for: fields, since: started)
        let summary = owners + log + fields.map(\.summary)
        let final = restoration.flatMap { result in Result { () throws(PointerError) in try result.confirmed } }
        let cleanup: [String] =
            switch final {
            case .success: []
            case .failure(let error): ["Filter restoration failed. \(error.localizedDescription)"]
            }
        let clean = cleanup.isEmpty && !fields.isEmpty && fields.allSatisfy(\.restored)
        do throws(PointerError) {
            let snapshot = try update.confirmed
            let diagnostic = snapshot.diagnostic(along: .vertical)
            let algorithm = curve == nil ? diagnostic?.observed : .parametric
            let confirmation = try (index ?? before.index).flatMap { selected throws(PointerError) in
                try algorithm.flatMap { mode throws(PointerError) in try snapshot.confirms(mode, at: selected, parameters: curve) }
            }
            let result = "algorithm: \(diagnostic?.algorithm ?? "unknown")\tconfirmed: \(confirmation.map { String($0) } ?? "unavailable")"
            let failures = confirmation == true ? [] : ["The active filter did not confirm the requested setting."]
            return .init(lines: summary + [result], clean: clean, failures: cleanup + failures)
        } catch { return .init(lines: summary, clean: clean, failures: cleanup + [error.localizedDescription]) }
    }

    private nonisolated static func clients(for fields: [RouteReading], since started: Date) async -> [String] {
        do {
            let servers = try ProcessInstance.all().filter { ProcessInstance.name(of: $0.pid) == "WindowServer" }
            let server = try Archive.MeasurementError.require(servers.count == 1 ? servers.first : nil, or: .unmatched("WindowServer"))
            let messages = try await Set(fields.map(\.key)).sorted().concurrentMap { key async throws(ProcessError) in
                try await LogEntry.history(of: .process(server), since: started, limit: fields.count, matching: .matching(text: key))
            }
            let entries = messages.joined().sorted(using: KeyPathComparator(\.date)).map { entry in
                "log: \(entry.date.ISO8601Format())\tprocess: \(entry.process)\tsender: \(entry.sender)\tmessage: \(entry.composedMessage)"
            }
            return entries.isEmpty ? ["client log: unavailable"] : entries
        } catch { return ["client log: \(error.localizedDescription)"] }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension Capture {
    @concurrent fileprivate func report() async throws(CancellationError) -> Experiment.Report {
        let failures = reportFailures.flatMap { connection, messages in messages.map { "source: \(connection.uuidString)\tinterrupted: \($0)" } }
        let totals = ["run: \(id.uuidString)\tdate: \(date.ISO8601Format())", "reports: \(inputs.count)\traw packets: \(inputs.count { $0.report != nil })\tunsupported: \(unsupported)"]
        let stages = try Experiment.Stage.allCases.map { stage throws(CancellationError) in
            try CancellationError.checkCancellation()
            let events = outputs.lazy.filter { $0.stage == stage }
            return "\(stage.rawValue): \(events.count)\tunknown sender: \(events.count { $0.device == nil })\tinterruptions: \(interruptions[stage, default: 0])"
        }
        let routes = devices.flatMap { device in
            Experiment.Route.allCases.flatMap { route -> [String] in
                let name = "device: \(device.name)\tid: \(device.id.uuidString)\troute: \(route.rawValue)"
                let unavailable = device.unavailable[route].map { ["\(name)\tunavailable: \($0)"] } ?? []
                let counts = Experiment.Stage.allCases.compactMap { stage -> String? in
                    let pairs = matches(route, from: device.id, at: stage)
                    let total = pairs.indices.count + pairs.missing + pairs.ambiguous
                    return total == 0 ? nil : "\(name)\tstage: \(stage.rawValue)\tpaired: \(pairs.indices.count)/\(total)\tmissing: \(pairs.missing)\tambiguous: \(pairs.ambiguous)"
                }
                return unavailable + counts
            }
        }
        let issues = [inputs.isEmpty ? "No physical pointing reports were available." : nil, complete ? nil : "Capture was interrupted or contained unsupported input."]
        return .init(lines: totals + stages + routes, clean: clean, failures: failures + issues.compactMap(\.self))
    }
}
