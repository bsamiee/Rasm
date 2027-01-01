public import Foundation
internal import MemberwiseInit
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Instrument: Codable, Sendable {
    public let id: UUID
    public let name: String
    public let model: String?
    public let sensor: PointerCalibration?
    public let tracking: PointerTransfer?
    public let scrolling: WheelTransfer?
    public let horizontal: WheelTransfer?
    public let pointsPerLine: Double
    public let minimumLines: Double
    public let unavailable: [Experiment.Route: String]
    public let fineStepsPerNotch: Double?
    public let defaultDPI: Int?

    public static func model(vendor: UInt32, product: UInt32) -> String {
        [vendor, product].map { number in
            let digits = String(number, radix: 16)
            return String(repeating: "0", count: max(0, 4 - digits.count)) + digits
        }.joined(separator: ":")
    }

    public var relations: [Experiment.Route] { Experiment.Route.allCases.filter { $0 == .tracking ? tracking != nil : scrolling != nil || horizontal != nil } }

    public func activity(_ streams: [[Capture.Input]]) throws(PointerError) -> (sensor: PointerCalibration?, tracking: [Double], scrolling: [Double], pan: [Double]) {
        let motion = try sensor.map { sensor throws(PointerError) in
            let intervals = streams.flatMap { stream in
                let moving = stream.filter { $0.moves(.tracking) }
                return zip(moving, moving.dropFirst()).compactMap { first, next in next.time > first.time ? (next.counts, next.time - first.time) : nil }
            }
            let calibration = try PointerCalibration(
                dpi: sensor.dpi, reportRate: sensor.reportRate ?? PointerCalibration.reportRate(from: intervals.lazy.map(\.1)), pointsPerMillimeter: sensor.pointsPerMillimeter,
                backingScale: sensor.backingScale)
            let speeds = try intervals.map { counts, gap throws(PointerError) in
                try PointerCalibration.measure(counts, horizontal: calibration, vertical: calibration, elapsed: gap).centimetersPerSecond
            }.compactMap(\.self)
            return (sensor: calibration, tracking: speeds)
        }
        func rates(_ axis: KeyPath<SIMD2<Int64>, Int64>) -> [Double] { streams.flatMap { stream in SpeedDistribution.stepRates(of: stream.lazy.map { (Double($0.wheel[keyPath: axis]), $0.time) }) } }
        return (motion?.sensor, motion?.tracking ?? [], rates(\.y), rates(\.x))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Capture {
    public var streams: [UUID: [[Input]]] {
        Dictionary(grouping: inputs, by: \.device).mapValues { samples in Dictionary(grouping: samples, by: \.source).values.sorted(using: KeyPathComparator(\.first?.time)) }
    }
}
