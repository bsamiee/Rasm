private import Concurrency
internal import CoreGraphics
public import Desktop
internal import Encoding
public import Files
public import Foundation
public import Host
internal import Hosting
public import Pointer
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct InputArchive: Sendable {
    public enum Query: Codable, Sendable {
        case all, host, person
        case device(UUID)
        case name(String)
        case model(DeviceModel.Identifier)
        case display(UUID)
        case run(UUID)

        fileprivate struct Selection {
            var includesHost = false
            var device: (InputCapture.Device) -> Bool = { _ in false }
            var display: (Display.Configuration) -> Bool = { _ in false }
            var run: UUID?
            var probe: (Probe) -> Bool = { _ in false }
        }

        fileprivate var selection: Selection {
            switch self {
            case .all: Selection(includesHost: true, device: { _ in true }, display: { _ in true }, probe: { _ in true })
            case .host: Selection(includesHost: true)
            case .person: Selection(device: { _ in true })
            case .device(let id): Selection(device: { $0.id == id }, probe: { $0.device == id })
            case .name(let name): Selection(device: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
            case .model(let id): Selection(device: { $0.model == id }, display: { $0.model.flatMap { DeviceModel.Identifier(vendorID: $0.vendor, productID: $0.product) } == id })
            case .display(let id): Selection(display: { $0.uuid == id })
            case .run(let id): Selection(run: id, probe: { $0.id == id })
            }
        }
    }

    public struct SystemVersion: Codable, Sendable {
        public let major: Int
        public let minor: Int
        public let patch: Int
        public let build: String
        public let pointsPerLine: Double?

        init(_ process: ProcessInfo, pointsPerLine: Double?) throws(HostError) {
            let version = process.operatingSystemVersion
            (major, minor, patch) = (version.majorVersion, version.minorVersion, version.patchVersion)
            build = try process.operatingSystemBuild
            self.pointsPerLine = pointsPerLine
        }
    }

    public struct Record: Codable, Sendable {
        public let id: UUID
        public let date: Date
        public let host: SystemVersion?
        public let displays: [Display.Configuration]
        public let characteristics: [InputCapture.Characteristics]

        fileprivate func selecting(_ selection: Query.Selection) -> Self? {
            let host = selection.includesHost ? self.host : nil
            let screens = displays.filter(selection.display)
            let devices = characteristics.filter { selection.device($0.device) }
            return host == nil && screens.isEmpty && devices.isEmpty ? nil : Self(id: id, date: date, host: host, displays: screens, characteristics: devices)
        }
    }

    public struct Inventory: Codable, Sendable {
        public let host: SystemVersion?
        public let displays: [Display.Configuration]
        public let devices: [InputCapture.Device]
        public let records: [Record]
        public let probes: [Probe]
        public let run: InputCapture.Summary?
    }

    public struct Probe: Codable, Sendable {
        public struct Tap: Codable, Sendable {
            public let id: UInt32
            public let stage: UInt32
            public let process: Int32
            public let name: String?
        }

        public struct Message: Codable, Sendable {
            public let date: Date
            public let process: Int32
            public let name: String
            public let sender: String
            public let message: String
        }

        public let id: UUID
        public let device: UUID
        public let date: Date
        public let taps: [Tap]
        public let result: PointerFilter.Probe
        public let messages: [Message]
        public let logFailure: InputCapture.Issue?
    }

    struct Index: Codable, Sendable {
        var records: [Record] = []
        var probes: [Probe] = []
    }

    private let index: CodableFile<Index>
    private let format: DocumentFormat
    private let quantiles: [Double]
    public let tolerance: Duration

    public init(index: URL, format: DocumentFormat, quantiles: [Double], tolerance: Duration) throws(InputCapture.Failure) {
        try InputCapture.Failure.require(tolerance >= .zero, .invalidTolerance)
        try quantiles.first { !(0...1).contains($0) }.map(InputCapture.Failure.invalidQuantile)?.raise()
        self.index = .init(index)
        (self.format, self.quantiles, self.tolerance) = (format, quantiles, tolerance)
    }

    private func file(_ run: UUID) -> CodableFile<InputCapture> { .init(index.url.deletingLastPathComponent().appending(component: run.uuidString), format: format) }

    public func runs() throws(FileError) -> [UUID] { try index.read()?.records.map(\.id) ?? [] }

    public func read(_ id: UUID) throws(MeasurementError) -> InputCapture {
        try MeasurementError.catching {
            try Task.checkCancellation()
            let capture = try InputCapture.Failure.require(file(id).read(), or: .missingRun(id))
            try InputCapture.Failure.require(capture.id == id, .wrongRun(id))
            return capture
        }
    }

    @concurrent public func record(_ capture: InputCapture) async throws(MeasurementError) -> InputCapture.Summary {
        try MeasurementError.catching {
            let summary = try capture.summarize(matching: tolerance)
            let record = try Record(
                id: capture.id, date: capture.date, host: SystemVersion(.processInfo, pointsPerLine: capture.devices.first?.pointsPerLine), displays: capture.displays,
                characteristics: capture.characteristics(quantiles: quantiles))
            let run = file(capture.id)
            try Task.checkCancellation()
            try index.url.deletingLastPathComponent().createDirectory()
            let written = try run.commit(capture, replacing: .matching(nil))
            let updated = Result { () throws(FileError) in
                try index.update { current in
                    var next = current ?? Index()
                    next.records.append(record)
                    return (next, ())
                }
            }.mapError { error in error.adding([written.warning, FileError.failure { () throws(FileError) in _ = try run.url.remove() }]) }
            try FileError([written.warning, updated.get().warning])?.raise()
            return summary
        }
    }

    @concurrent public func inventory(_ query: Query, devices: [InputCapture.Device], displays: [Display.Configuration], pointsPerLine: Double) async throws(MeasurementError) -> Inventory {
        try MeasurementError.catching {
            let saved = try index.read() ?? Index()
            let selection = query.selection
            let host = try selection.includesHost ? SystemVersion(.processInfo, pointsPerLine: pointsPerLine) : nil
            let run = try selection.run.flatMap { id in try saved.records.first { $0.id == id }.map { try read($0.id).summarize(matching: tolerance) } }
            let current = devices.filter(selection.device)
            let screens = displays.filter(selection.display)
            let records = saved.records.compactMap { $0.selecting(selection) }
            let matching = Set(current.map(\.id) + records.flatMap { $0.characteristics.map(\.device.id) })
            let probes = saved.probes.filter { selection.probe($0) || matching.contains($0.device) }
            try InputCapture.Failure.require(host != nil || run != nil || !records.isEmpty || !current.isEmpty || !screens.isEmpty || !probes.isEmpty, .unmatched)
            return Inventory(host: host, displays: screens, devices: current, records: records, probes: probes, run: run)
        }
    }

    @concurrent public func probe(
        id: UUID, device: UUID, filter: PointerFilter.Snapshot, axis: WheelEvent.Axis, index requested: Double?, curve: ParametricCurve?
    ) async throws(MeasurementError) -> Probe {
        try await MeasurementError.catching {
            let taps = try EventTap.installed().filter(\.enabled).map { tap in
                Probe.Tap(id: tap.eventTapID, stage: tap.tapPoint.rawValue, process: tap.tappingProcess, name: try? ProcessInstance.processName(of: tap.tappingProcess))
            }
            let started = Date.now
            let result = try PointerFilter(serviceID: filter.serviceID).probe(filter.subject, along: axis, index: requested, curve: curve)
            let logs = await Result { () async throws(any Error) in
                let executable = try LaunchdJob.windowServer.executable
                let servers = try ProcessInstance.all(executing: { $0 == executable })
                let server = try InputCapture.Failure.require(servers.count == 1 ? servers.first : nil, or: .unmatched)
                let keys = Set(result.fields.map(\.address.key))
                let messages = try await keys.concurrentMap { key async throws(ProcessError) in
                    try await LogEntry.history(of: .process(server), since: started, limit: result.fields.count, matching: .matching(text: key))
                }
                return messages.joined().sorted(using: KeyPathComparator(\.date)).map { entry in
                    Probe.Message(date: entry.date, process: entry.processIdentifier, name: entry.process, sender: entry.sender, message: entry.composedMessage)
                }
            }
            let probe = Probe(id: id, device: device, date: started, taps: taps, result: result, messages: logs.success ?? [], logFailure: logs.failure.map { InputCapture.Issue(AutomationError($0)) })
            try index.url.deletingLastPathComponent().createDirectory()
            try index.update { current in
                var next = current ?? Index()
                next.probes.append(probe)
                return (next, ())
            }.warning?.raise()
            try Task.checkCancellation()
            return probe
        }
    }
}
