internal import Algorithms
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CubicTube: Equatable, Sendable {
    public var start: SIMD4<Float>
    public var startHandle: SIMD4<Float>
    public var endHandle: SIMD4<Float>
    public var end: SIMD4<Float>
    public var color: SIMD4<Float> = .one
}

private struct TubeStation {
    let middle: SIMD3<Float>
    let radius: Float
    let along: SIMD3<Float>
    let lean: Float
    var aside: SIMD3<Float> = .zero

    func turned(from earlier: Self) -> Self {
        let step = middle - earlier.middle
        let square = simd_length_squared(step)
        let sideward: Float = square > 0 ? 2 * simd_dot(step, earlier.aside) / square : 0
        let onward: Float = square > 0 ? 2 * simd_dot(step, earlier.along) / square : 0
        let side: SIMD3<Float> = earlier.aside - sideward * step
        let way: SIMD3<Float> = earlier.along - onward * step
        let across: SIMD3<Float> = along - way
        let bend = simd_length_squared(across)
        let share: Float = bend > 1e-12 ? 2 * simd_dot(across, side) / bend : 0
        return standing(on: side - share * across)
    }

    func standing(on side: SIMD3<Float>) -> Self {
        var station = self
        station.aside = simd_normalize(side - along * simd_dot(side, along))
        return station
    }

    func ring(of sides: Int) -> [(place: SIMD3<Float>, normal: SIMD3<Float>)] {
        let up = simd_cross(along, aside)
        return (0..<sides).map { side in
            let angle = 2 * Float.pi * Float(side) / Float(sides)
            let (right, rise): (Float, Float) = (cos(angle), sin(angle))
            let outward: SIMD3<Float> = aside * right + up * rise
            let steepness: Float = (1 - lean * lean).squareRoot()
            let normal: SIMD3<Float> = outward * steepness + along * lean
            return (middle + outward * radius, normal)
        }
    }
}

// --- [SWEEPING] ------------------------------------------------------------------------

extension CubicTube {
    private static let finest = 256

    private var controls: [SIMD4<Float>] { [start, startHandle, endHandle, end] }

    fileprivate var isDrawn: Bool { controls.allSatisfy { control in control.w > 0 && (0..<4).allSatisfy { lane in control[lane].isFinite } } }

    private func place(at share: Float) -> (place: SIMD4<Float>, slope: SIMD4<Float>) {
        let (first, second, third) = (mix(start, startHandle, t: share), mix(startHandle, endHandle, t: share), mix(endHandle, end, t: share))
        let (before, after) = (mix(first, second, t: share), mix(second, third, t: share))
        return (mix(before, after, t: share), 3 * (after - before))
    }

    private func heading(at share: Float) -> SIMD3<Float> {
        let slopes: [SIMD4<Float>] = [place(at: share).slope, place(at: share < 0.5 ? share + 1e-3 : share - 1e-3).slope, end - start]
        let ways = slopes.map { slope in simd_make_float3(slope) }
        return simd_normalize(ways.first { way in simd_length_squared(way) > 1e-14 } ?? SIMD3(0, 0, 1))
    }

    fileprivate func stations(sides: Int, within tolerance: Float) -> [TubeStation] {
        let first: SIMD4<Float> = start - 2 * startHandle + endHandle
        let last: SIMD4<Float> = startHandle - 2 * endHandle + end
        let pieces: Float = (0.75 * max(simd_length(first), simd_length(last)) / max(tolerance, .ulpOfOne)).squareRoot()
        let steps = min(max(Int(pieces.rounded(.up)), 1), Self.finest)
        let rounds = max(sides / 4, 1)
        func cap(at share: Float, ending: Bool) -> [TubeStation] {
            let (at, way) = (place(at: share).place, heading(at: share))
            return (0..<rounds).map { step in
                let turn = ending ? step + 1 : step - rounds
                let angle: Float = .pi / 2 * Float(turn) / Float(rounds)
                let (reach, lean): (Float, Float) = (cos(angle), sin(angle))
                let isPole = ending ? step == rounds - 1 : step == 0
                return TubeStation(middle: simd_make_float3(at) + way * (at.w * lean), radius: isPole ? 0 : at.w * reach, along: way, lean: lean)
            }
        }
        let body = (0...steps).map { step in
            let share = Float(step) / Float(steps)
            let (at, slope) = place(at: share)
            let run = simd_length(simd_make_float3(slope))
            return TubeStation(middle: simd_make_float3(at), radius: at.w, along: heading(at: share), lean: run > 0 ? -slope.w / (run * run + slope.w * slope.w).squareRoot() : 0)
        }
        let runs: [[TubeStation]] = [cap(at: 0, ending: false), body, cap(at: 1, ending: true)]
        let stations = Array(runs.joined())
        let begun = stations[0].standing(on: abs(stations[0].along.z) < 0.9 ? SIMD3(0, 0, 1) : SIMD3(1, 0, 0))
        return Array(stations.dropFirst().reductions(begun) { held, station in station.turned(from: held) })
    }
}

extension ViewportMesh {
    public init(tubes: [CubicTube], sides: Int = 12, within tolerance: Float = 0.001, from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(!tubes.isEmpty && sides >= 3 && tubes.allSatisfy(\.isDrawn), .parameters)
        let swept = tubes.map { tube in tube.stations(sides: sides, within: tolerance) }
        let starts = swept.map(\.count).reductions(0) { start, count in start + count }
        let limit = Int(UInt32.max) / (6 * sides)
        try RenderingError.require(starts[tubes.count] <= limit, .capacity(starts[tubes.count], limit: limit))
        let rings = swept.joined().flatMap { station in station.ring(of: sides) }
        let faces = zip(swept, starts).map { stations, first in
            product(0..<(stations.count - 1), 0..<sides).flatMap { station, side -> [UInt32] in
                let (low, high) = ((first + station) * sides, (first + station + 1) * sides)
                let next = (side + 1) % sides
                let (one, other) = ([low + side, low + next, high + next], [low + side, high + next, high + side])
                let corners: [Int] = (stations[station].radius > 0 ? one : []) + (stations[station + 1].radius > 0 ? other : [])
                return corners.map { corner in UInt32(corner) }
            }
        }
        let isPlain = tubes.allSatisfy { tube in tube.color == .one }
        let colors: [SIMD4<Float>] = zip(tubes, swept).flatMap { tube, stations in repeatElement(tube.color, count: stations.count * sides) }
        let parts: [UInt32] = faces.enumerated().flatMap { index, corners in repeatElement(UInt32(index), count: corners.count / 3) }
        try self.init(
            positions: rings.map(\.place), triangles: faces.flatMap(\.self), normals: rings.map(\.normal), colors: isPlain ? [] : colors, parts: parts, from: origin, on: device)
    }
}
