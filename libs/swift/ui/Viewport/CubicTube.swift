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
        let steepness = max(0, 1 - lean * lean).squareRoot()
        return (0..<sides).map { side in
            let angle = 2 * Float.pi * Float(side) / Float(sides)
            let (right, rise): (Float, Float) = (cos(angle), sin(angle))
            let outward: SIMD3<Float> = aside * right + up * rise
            let normal: SIMD3<Float> = outward * steepness + along * lean
            return (middle + outward * radius, normal)
        }
    }
}

// --- [SWEEPING]

extension CubicTube {
    fileprivate var isDrawn: Bool { [start, startHandle, endHandle, end].allSatisfy { control in control.w > 0 && control.isFinite } }

    fileprivate func stations(rounds: Int, within tolerance: Float, maximumSegments: Int, limit: Int) throws(RenderingError) -> [TubeStation] {
        let first: SIMD4<Float> = start - 2 * startHandle + endHandle
        let last: SIMD4<Float> = startHandle - 2 * endHandle + end
        let pieces: Float = (0.75 * max(simd_length(first), simd_length(last)) / max(tolerance, .ulpOfOne)).squareRoot()
        let steps = min(maximumSegments, max(1, Int(exactly: pieces.rounded(.up)) ?? maximumSegments))
        let available = limit - 2 * rounds - 1
        try RenderingError.require(steps <= available, .capacity(steps, limit: max(0, available)))
        let body = (0...steps).map { step in
            let share = Float(step) / Float(steps)
            let (a, b, c) = (mix(start, startHandle, t: share), mix(startHandle, endHandle, t: share), mix(endHandle, end, t: share))
            let (before, after) = (mix(a, b, t: share), mix(b, c, t: share))
            let (at, slope) = (mix(before, after, t: share), 3 * (after - before))
            let velocity = simd_make_float3(slope)
            let run = simd_length(velocity)
            let along: SIMD3<Float>
            switch run {
            case 0:
                let acceleration = simd_make_float3(mix(first, last, t: share))
                let directions = [share < 0.5 ? acceleration : -acceleration, simd_make_float3(last - first)]
                along = directions.first { simd_length_squared($0) > 0 }.map { simd_normalize($0) } ?? SIMD3(0, 0, 1)
            default: along = velocity / run
            }
            return TubeStation(middle: simd_make_float3(at), radius: at.w, along: along, lean: run > 0 ? -slope.w / simd_length(slope) : 0)
        }
        func cap(at station: TubeStation, ending: Bool) -> [TubeStation] {
            (0..<rounds).map { step in
                let turn = ending ? step + 1 : step - rounds
                let angle: Float = .pi / 2 * Float(turn) / Float(rounds)
                let (reach, lean): (Float, Float) = (cos(angle), sin(angle))
                let isPole = ending ? step == rounds - 1 : step == 0
                return TubeStation(middle: station.middle + station.along * (station.radius * lean), radius: isPole ? 0 : station.radius * reach, along: station.along, lean: lean)
            }
        }
        let stations = cap(at: body[0], ending: false) + body + cap(at: body[steps], ending: true)
        let axis = stations[0].along
        let begun = stations[0].standing(on: abs(axis.z) <= abs(axis.x) ? SIMD3(0, 0, 1) : SIMD3(1, 0, 0))
        return Array(stations.dropFirst().reductions(begun) { held, station in station.turned(from: held) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportMesh {
    public init(tubes: [CubicTube], sides: Int = 12, within tolerance: Float = 0.001, maximumSegments: Int = 256, from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(!tubes.isEmpty && sides >= 3 && maximumSegments > 0 && tubes.allSatisfy(\.isDrawn), .parameters)
        let limit = Int(UInt32.max) / 6 / sides
        let rounds = max(sides / 4, 1)
        let swept = try tubes.map { tube throws(RenderingError) in try tube.stations(rounds: rounds, within: tolerance, maximumSegments: maximumSegments, limit: limit) }
        let starts = swept.map(\.count).reductions(0, +)
        try RenderingError.require(starts[tubes.count] <= limit, .capacity(starts[tubes.count], limit: limit))
        let rings = swept.joined().flatMap { station in station.ring(of: sides) }
        let faces = zip(swept, starts).map { stations, first in
            product(0..<(stations.count - 1), 0..<sides).flatMap { station, side -> [UInt32] in
                let (low, high) = ((first + station) * sides, (first + station + 1) * sides)
                let next = (side + 1) % sides
                let one: [Int] = stations[station].radius > 0 ? [low + side, low + next, high + next] : []
                let other: [Int] = stations[station + 1].radius > 0 ? [low + side, high + next, high + side] : []
                return (one + other).map { corner in UInt32(corner) }
            }
        }
        let isPlain = tubes.allSatisfy { tube in tube.color == .one }
        let colors: [SIMD4<Float>] = isPlain ? [] : zip(tubes, swept).flatMap { tube, stations in repeatElement(tube.color, count: stations.count * sides) }
        let parts: [UInt32] = faces.enumerated().flatMap { index, corners in repeatElement(UInt32(index), count: corners.count / 3) }
        try self.init(positions: rings.map(\.place), triangles: faces.flatMap(\.self), normals: rings.map(\.normal), colors: colors, parts: parts, from: origin, on: device)
    }
}
