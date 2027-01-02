private import Algorithms
public import AppKit
public import Concurrency
internal import CoreGraphics
public import Desktop
private import Dispatch
public import Encoding
public import Files
public import Foundation
public import JSONRPC
internal import MemberwiseInit
public import Pointer
private import Synchronization
private import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct InputCapture: Identifiable, Codable, Sendable {
    public enum Failure: LocalizedError, Equatable, Codable, Sendable {
        case noEvents, unordered, invalidTolerance
        case invalidQuantile(Double)
        case interrupted(Stage)
        case inactiveTaps
        case missingRun(UUID)
        case wrongRun(UUID)
        case missingRuns, missingDevice, missingReports
        case missingTransfer(PointerFilter.Subject)
        case continuousWheel, missingCalibration, unavailable, unmatched, timeLimit
        case invalidStream

        public var errorDescription: String? {
            switch self {
            case .noEvents: String(localized: "No input events were recorded.", bundle: .module)
            case .unordered: String(localized: "Input events must be in chronological order.", bundle: .module)
            case .invalidTolerance: String(localized: "Measurement tolerances must be finite and nonnegative.", bundle: .module)
            case .invalidQuantile(let rank): String(localized: "The quantile \(rank) must be between zero and one.", bundle: .module)
            case .interrupted(.hid): String(localized: "HID event delivery was interrupted.", bundle: .module)
            case .interrupted(.session): String(localized: "Session event delivery was interrupted.", bundle: .module)
            case .interrupted(.annotated): String(localized: "Annotated event delivery was interrupted.", bundle: .module)
            case .inactiveTaps: String(localized: "A required event tap did not start.", bundle: .module)
            case .missingRun(let id): String(localized: "No recording exists for run \(id.uuidString).", bundle: .module)
            case .wrongRun(let id): String(localized: "The saved recording does not belong to run \(id.uuidString).", bundle: .module)
            case .missingRuns: String(localized: "There are no saved runs.", bundle: .module)
            case .missingDevice: String(localized: "Select a connected pointing device.", bundle: .module)
            case .missingReports: String(localized: "There are no input reports to measure.", bundle: .module)
            case .missingTransfer(.tracking): String(localized: "The device has no recorded tracking transfer.", bundle: .module)
            case .missingTransfer(.scrolling): String(localized: "The device has no recorded scrolling transfer.", bundle: .module)
            case .continuousWheel: String(localized: "Discrete wheel verification cannot use continuous scrolling events.", bundle: .module)
            case .missingCalibration: String(localized: "The device has no pointer calibration.", bundle: .module)
            case .unavailable: String(localized: "The requested measurement is unavailable.", bundle: .module)
            case .unmatched: String(localized: "The selection must identify exactly one matching item.", bundle: .module)
            case .timeLimit: String(localized: "The measurement duration must be positive and fit within the time limit.", bundle: .module)
            case .invalidStream: String(localized: "Select a recording that contains measurable scroll travel.", bundle: .module)
            }
        }
    }

    public enum Stage: String, CaseIterable, Codable, Sendable {
        case hid, session, annotated

        fileprivate var tap: (location: CGEventTapLocation, placement: CGEventTapPlacement) {
            switch self {
            case .hid: (.cghidEventTap, .headInsertEventTap)
            case .session: (.cgSessionEventTap, .headInsertEventTap)
            case .annotated: (.cgAnnotatedSessionEventTap, .tailAppendEventTap)
            }
        }
    }

    public struct Issue: Codable, Sendable {
        public let domain: String
        public let reason: String
        public let values: [String]

        public init(_ error: any DomainError) {
            domain = type(of: error).errorDomain
            reason = error.reason.name
            values = error.reason.values
        }
    }

    @MemberwiseInit(.public) public struct Input: Codable, Sendable {
        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Source: Hashable, Codable, Sendable {
            public enum Channel: String, Codable, Sendable { case elements, relative, xy, wheel, rawWheel, thumbwheel }

            public let connection: UUID
            public let channel: Channel
            public let reportID: UInt8?
            public let address: UInt8?
        }

        public let device: UUID
        public let source: Source
        public let time: Duration
        public let counts: SIMD2<Int64>
        public let wheel: SIMD3<Int64>
        public let report: Data?

        func moves(_ subject: PointerFilter.Subject) -> Bool { subject == .tracking ? counts != .zero : wheel != .zero }
    }

    @MemberwiseInit(.public) public struct Output: Codable, Sendable {
        public let stage: Stage
        public let time: Duration
        public let sender: UInt64?
        public let device: UUID?
        public let location: SIMD2<Double>
        public let delta: SIMD2<Double>
        public let scroll: WheelEvent.Quartz?

        func measures(_ subject: PointerFilter.Subject) -> Bool { (scroll == nil) == (subject == .tracking) }
    }

    @MemberwiseInit(.public) public struct Reports: Codable, Sendable {
        public let samples: [Input]
        @Init(default: [:]) public let failures: [UUID: [Issue]]
        @Init(default: 0) public let unsupported: Int
    }

    public struct Pairing: Sendable {
        public let indices: [Duration: Int]
        public let missing: Int
        public let ambiguous: Int
        public var total: Int { indices.count + missing + ambiguous }

        public init(reports: [Duration], arrivals: [(index: Int, time: Duration)], tolerance: Duration) throws(Failure) {
            try Failure.require(tolerance >= .zero, .invalidTolerance)
            let width = max(1, tolerance.attoseconds)
            func bucket(_ time: Duration) -> Int128 { time.attoseconds / width }
            let inputs = Dictionary(grouping: reports, by: bucket)
            let outputs = Dictionary(grouping: arrivals, by: { bucket($0.time) })
            func near<Value>(_ time: Duration, in groups: [Int128: [Value]], at stamp: (Value) -> Duration) -> [Value] {
                let key = bucket(time)
                return [key &- 1, key, key &+ 1].flatMap { groups[$0, default: []] }.filter { value in
                    let other = stamp(value)
                    return UInt128(bitPattern: max(time, other).attoseconds &- min(time, other).attoseconds) <= UInt128(tolerance.attoseconds)
                }
            }
            let candidates = reports.map { time in (time: time, matches: near(time, in: outputs, at: \.time)) }
            missing = candidates.count { $0.matches.isEmpty }
            let unique = candidates.filter { candidate in candidate.matches.count == 1 && near(candidate.matches[0].time, in: inputs, at: { $0 }).count == 1 }
            indices = Dictionary(uniqueKeysWithValues: unique.map { time, matches in (time, matches[0].index) })
            ambiguous = reports.count - missing - indices.count
        }
    }

    public let id: UUID
    public let date: Date
    public let displays: [Display.Configuration]
    public let devices: [Device]
    public let reports: Reports
    public let outputs: [Output]
    public let interruptions: [Stage: Int]
    public let isClean: Bool

    public var isComplete: Bool { isClean && !reports.samples.isEmpty && reports.failures.isEmpty && reports.unsupported == 0 && interruptions.isEmpty }

    var streams: [UUID: [[Input]]] {
        Dictionary(grouping: reports.samples, by: \.device).mapValues { samples in Dictionary(grouping: samples, by: \.source).values.sorted(using: KeyPathComparator(\.first?.time)) }
    }

    public func recording(at stage: Stage, device: UUID? = nil) throws(Failure) -> InputRecording<WheelEvent.Quartz> {
        try Failure.require(interruptions[stage] == nil, .interrupted(stage))
        let events = outputs.filter { $0.stage == stage && (device == nil || $0.device == device) }
        let samples = events.compactMap { event in event.scroll.map { (event.time, $0) } }
        return try InputRecording(samples)
    }

    // --- [CAPTURE]

    private final class Tap: Sendable {
        let stage: Stage
        private let pending: RingBuffer<Output>
        private let arrivals = DispatchSource.makeUserDataAddSource()
        private let interruption = DispatchSource.makeUserDataAddSource()
        private let stored = Mutex<[Output]>([])
        private let lost = Atomic<Int>(0)
        private let port = Mutex<EventTap?>(nil)

        init(_ stage: Stage, capacity: Int, events: NSEvent.EventTypeMask, owners: [UInt64: UUID]) throws(WindowServerError) {
            self.stage = stage
            pending = RingBuffer(capacity: capacity)
            arrivals.setEventHandler { [weak self] in self?.drain() }
            interruption.setEventHandler { [weak self] in self?.isEnabled = true }
            arrivals.activate()
            interruption.activate()
            let (location, placement) = stage.tap
            let tap = try unsafe EventTap(.location(location), eventsOfInterest: events.rawValue, placement: placement, options: .listenOnly, enabled: false) { [weak self] _, _, type, event in
                self?.receive(type, event, owners: owners)
                return event
            }
            port.withLock { installed in installed = tap }
        }

        var isEnabled: Bool {
            get { port.withLock { tap in tap?.isEnabled == true } }
            set { port.withLock { tap in tap?.isEnabled = newValue } }
        }

        var outputs: [Output] {
            drain()
            return stored.withLock(\.self)
        }

        var losses: Int { lost.load(ordering: .relaxed) }

        func invalidate() { port.withLock { tap in tap.take() }?.invalidate() }

        private func drain() { stored.withLock { outputs in outputs.append(contentsOf: sequence(state: pending) { queue in queue.popFirst() }) } }

        private func receive(_ type: CGEventType, _ event: CGEvent, owners: [UInt64: UUID]) {
            switch type {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                lost.wrappingAdd(1, ordering: .relaxed)
                interruption.add(data: 1)
            default:
                let (sender, point) = (event.senderID, event.location)
                let output = Output(
                    stage: stage, time: event.uptime(), sender: sender, device: sender.flatMap { owners[$0] }, location: SIMD2(point.x, point.y), delta: event.pointerDelta,
                    scroll: WheelEvent.Quartz(event))
                let added = pending.write { slot in slot = output } == nil ? 0 : 1
                lost.wrappingAdd(1 - added, ordering: .relaxed)
                arrivals.add(data: UInt(added))
            }
        }
    }

    @concurrent public static func record(
        id: UUID, displays: [Display.Configuration], devices: [Device], owners: [UInt64: UUID], capacity: Int, stages: [Stage] = Stage.allCases,
        events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel], collecting: @Sendable () async throws(any Error) -> Reports
    ) async throws(MeasurementError) -> Self {
        try await MeasurementError.catching {
            try Failure.require(capacity > 0 && !stages.isEmpty && !events.isEmpty, .inactiveTaps)
            let taps = try stages.uniqued().map { stage in try Tap(stage, capacity: capacity, events: events, owners: owners) }
            let date = Date.now
            func listen() async throws(any Error) -> Reports {
                defer { taps.forEach { tap in tap.invalidate() } }
                taps.forEach { tap in tap.isEnabled = true }
                try Failure.require(taps.allSatisfy(\.isEnabled), .inactiveTaps)
                return try await collecting()
            }
            let reports = try await listen()
            let outputs = taps.flatMap(\.outputs).sorted(using: KeyPathComparator(\.time))
            let losses = taps.map { ($0.stage, $0.losses) }.filter { $0.1 != 0 }
            try Failure.require(!reports.samples.isEmpty || !outputs.isEmpty || reports.unsupported > 0 || !reports.failures.isEmpty, .noEvents)
            return Self(
                id: id, date: date, displays: displays, devices: devices, reports: reports, outputs: outputs, interruptions: Dictionary(uniqueKeysWithValues: losses),
                isClean: taps.allSatisfy { !$0.isEnabled })
        }
    }
}

@DomainError public enum MeasurementError: ClassifyingError, CancellableError {
    case cancelled
    case input(InputCapture.Failure)
    case transfer(PointerError)
    case file(FileError)
    case transport(JSONRPCError)
    case automation(AutomationError)

    public init(classifying error: any Error) {
        self =
            switch error {
            case let failure as Self: failure
            case _ where error.isCancellation: .cancelled
            case let failure as InputCapture.Failure: .input(failure)
            case let failure as PointerError: .transfer(failure)
            case let failure as FileError: .file(failure)
            case JSONRPCError.transport(let cause): Self(cause)
            case let failure as JSONRPCError: .transport(failure)
            default: .automation(AutomationError(error))
            }
    }

    public var errorDescription: String? {
        switch self {
        case .cancelled: CancellationError().localizedDescription
        case .input(let failure): failure.errorDescription
        case .transfer(let failure): failure.localizedDescription
        case .file(let failure): failure.localizedDescription
        case .transport(let failure): failure.localizedDescription
        case .automation(let failure): failure.localizedDescription
        }
    }
}
