public import Automation
private import Compression
private import Encoding
private import Files
public import Foundation
public import JSONRPC
public import Keyboard
private import MemberwiseInit
public import Pointer
private import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public enum Experiment: Codable, Sendable {
    @MemberwiseInit(.public) public struct File: Codable, Sendable {
        public let url: URL
        public let events: [WheelEvent.Quartz]
    }

    public enum Stream<Recording: Codable & Sendable>: Codable, Sendable {
        case capture(UUID, stage: InputCapture.Stage, device: UUID?)
        case recording(Recording)

        @concurrent public func load(from archive: InputArchive) async throws(MeasurementError) -> (source: Stream<URL>, recording: InputRecording<WheelEvent.Quartz>) where Recording == File {
            try MeasurementError.catching {
                try Task.checkCancellation()
                return switch self {
                case .capture(let id, let stage, let device): try (.capture(id, stage: stage, device: device), archive.read(id).recording(at: stage, device: device))
                case .recording(let file): try (.recording(file.url), InputRecording(file.events) { .nanoseconds($0.timestamp) })
                }
            }
        }
    }

    public enum Drive: Codable, Sendable {
        public struct Motion: Codable, Sendable {
            public let seconds: Double
            public let x: Int8
            public let y: Int8
            public let wheel: Int8
            public let pan: Int8
        }

        public struct Key: Codable, Sendable {
            public let seconds: Double
            public let page: UInt16
            public let usage: UInt16
            public let isDown: Bool
        }

        case motion(vendor: UInt32, reports: [Motion])
        case keys(vendor: UInt32, layout: KeyboardReport.StandardType, reports: [Key])
    }

    public enum Report: Codable, Sendable {
        case read(InputArchive.Inventory)
        case capture(InputCapture.Summary)
        case drive(id: UUID, device: UInt64, planned: Int, elapsed: Duration?, isReleased: Bool, failure: InputCapture.Issue?)
        case replay(id: UUID, source: Stream<URL>, result: ScrollMeasurement)
        case probe(InputArchive.Probe)

        var succeeded: Bool {
            switch self {
            case .read: true
            case .capture(let capture): capture.isComplete
            case .drive(_, _, _, _, let released, let failure): released && failure == nil
            case .replay(_, _, let result): result.isComplete
            case .probe(let probe): probe.result.isConfirmed && probe.result.isRestored
            }
        }
    }

    public static let method: RemoteMethod<Self, Report> = "measure"
    public static let configuration = Server.Configuration(timeout: .seconds(150), maxConcurrentCalls: 1, maxConnections: 1)
    public static let budget = configuration.timeout - configuration.inputEndGrace
    static let tolerance = InputCapture.Tolerance(
        minimumCounts: 4, pointResolution: WheelEvent.Quartz.resolution.squareRoot(), relativeError: 0.006, wheelResolution: WheelEvent.Quartz.resolution, reversedAxes: .horizontal,
        history: WheelHistory())

    case read(InputArchive.Query)
    case capture(Duration)
    case drive(Drive)
    case replay(Stream<File>)
    case probe(PointerFilter.Subject, axis: WheelEvent.Axis, device: UUID?, index: Double?, curve: ParametricCurve?)

    public static func transport(in state: URL) -> Transport { .socket(state.appending(component: method.name)) }

    public static func archive(in state: URL) throws(InputCapture.Failure) -> InputArchive {
        try InputArchive(
            index: state.appending(component: method.name).appendingPathExtension(for: .json), format: .compressed(.json(), using: COMPRESSION_LZFSE), quantiles: [0.1, 0.5, 0.9, 0.99],
            tolerance: .microseconds(2))
    }
}
