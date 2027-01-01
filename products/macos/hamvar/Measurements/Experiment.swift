public import Desktop
public import Foundation
public import JSONRPC
public import Keyboard
internal import MemberwiseInit
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public enum Experiment: Codable, Sendable {
    public enum Stage: String, CaseIterable, Codable, Sendable { case hid, session, annotated }

    public enum Route: String, CaseIterable, Codable, Sendable { case tracking, scrolling }

    public enum Stream: Codable, Sendable {
        case capture(UUID, stage: Stage, device: UUID?)
        case recording([WheelEvent.Quartz], name: String)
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
            public let down: Bool
        }

        case motion(vendor: UInt32, reports: [Motion])
        case keys(vendor: UInt32, layout: KeyboardReport.StandardType, reports: [Key])
    }

    @MemberwiseInit(.public) public struct Request: Codable, Sendable {
        public static let method: RemoteMethod<Self, Report> = "measure"
        public let operation: Experiment
    }

    public enum Method: Decodable, Sendable { case measure(operation: Experiment) }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Report: Codable, Sendable {
        public let lines: [String]
        public let clean: Bool?
        @Init(default: []) public let failures: [String]
    }

    public static let limit: Duration = .seconds(150)
    public static let budget = limit - Server.Configuration().inputEndGrace

    case read(id: String?)
    case capture(seconds: Double)
    case drive(plan: Drive)
    case replay(Stream, to: String)
    case probe(route: Route, device: UUID?, index: Double?, curve: ParametricCurve?)
}

@MemberwiseInit(.public) public struct Capture: Codable, Sendable {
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
        public let wheel: SIMD2<Int64>
        public let report: Data?

        public func moves(_ route: Experiment.Route) -> Bool { route == .tracking ? counts != .zero : wheel != .zero }
    }

    @MemberwiseInit(.public) public struct Output: Codable, Sendable {
        public let stage: Experiment.Stage
        public let time: Duration
        public let sender: UInt64?
        public let device: UUID?
        public let location: SIMD2<Double>
        public let delta: SIMD2<Double>
        public let scroll: WheelEvent.Quartz?
    }

    public let id: UUID
    public let date: Date
    public let displays: [Display.Configuration]
    public let inputs: [Input]
    public let outputs: [Output]
    public let devices: [Instrument]
    public let clean: Bool
    public let reportFailures: [UUID: [String]]
    public let unsupported: Int
    public let interruptions: [Experiment.Stage: Int]

    public var complete: Bool { clean && reportFailures.isEmpty && unsupported == 0 && interruptions.isEmpty }

    public func matches(_ route: Experiment.Route, from device: UUID, at stage: Experiment.Stage) -> (indices: [Duration: Int], missing: Int, ambiguous: Int) {
        let tolerance = Duration.microseconds(2).attoseconds
        func bucket(_ time: Duration) -> Int128 { time.attoseconds / tolerance }
        let reports: [Duration] = inputs.compactMap { $0.device == device && $0.moves(route) ? $0.time : nil }
        let events = outputs.indices.filter { index in
            let event = outputs[index]
            return event.device == device && event.stage == stage && (event.scroll == nil) == (route == .tracking)
        }
        let stamps = Dictionary(grouping: reports, by: bucket)
        let arrivals = Dictionary(grouping: events, by: { bucket(outputs[$0].time) })
        func near<Value>(_ time: Duration, in groups: [Int128: [Value]], at stamp: (Value) -> Duration) -> [Value] {
            let key = bucket(time)
            return ((key - 1)...(key + 1)).flatMap { groups[$0, default: []] }.filter { (stamp($0).attoseconds &- time.attoseconds).magnitude <= tolerance }
        }
        let pairs: [(Duration, Int?)?] = reports.map { time -> (Duration, Int?)? in
            let candidates = near(time, in: arrivals, at: { outputs[$0].time })
            switch candidates.first {
            case nil: return nil
            case let index?:
                let unique = candidates.count == 1 && near(outputs[index].time, in: stamps, at: { $0 }).count == 1
                return (time, unique ? index : nil)
            }
        }
        let found = pairs.compactMap(\.self)
        let indices = Dictionary(uniqueKeysWithValues: found.compactMap { time, index in index.map { (time, $0) } })
        return (indices, pairs.count - found.count, found.count - indices.count)
    }
}
