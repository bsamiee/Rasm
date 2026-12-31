internal import Algorithms
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CubicTube: Equatable, Sendable {
    fileprivate struct Station {
        let middle: SIMD3<Double>
        let radius: Double
        let along: SIMD3<Double>
        let lean: Double
        var aside: SIMD3<Double> = .zero

        func turned(from earlier: Self) -> Self {
            func mirrored(_ way: SIMD3<Double>, across normal: SIMD3<Double>) -> SIMD3<Double> {
                let square = simd_length_squared(normal)
                return square > 0 ? way - 2 * simd_dot(way, normal) / square * normal : way
            }
            let step = middle - earlier.middle
            let bend = along - mirrored(earlier.along, across: step)
            return standing(on: mirrored(mirrored(earlier.aside, across: step), across: bend))
        }

        func standing(on side: SIMD3<Double>) -> Self {
            let level = side - along * simd_dot(side, along)
            let spare = abs(along.z) <= abs(along.x) ? SIMD3<Double>(0, 0, 1) : SIMD3<Double>(1, 0, 0)
            var station = self
            station.aside = simd_length_squared(level) > 1e-18 ? simd_normalize(level) : simd_normalize(spare - along * simd_dot(spare, along))
            return station
        }

        func ring(on circle: [SIMD2<Double>]) -> [(place: SIMD3<Float>, normal: SIMD3<Float>)] {
            let (up, steepness) = (simd_cross(along, aside), max(0, 1 - lean * lean).squareRoot())
            return (radius > 0 ? circle : [.zero]).map { point in
                let outward: SIMD3<Double> = aside * point.x + up * point.y
                return (SIMD3<Float>(middle + outward * radius), SIMD3<Float>(simd_normalize(outward * steepness + along * lean)))
            }
        }
    }

    public var start: SIMD4<Float>
    public var startHandle: SIMD4<Float>
    public var endHandle: SIMD4<Float>
    public var end: SIMD4<Float>
    public var color: SIMD4<Float> = .one
}

// --- [SWEEPING]

extension CubicTube {
    fileprivate var controls: [SIMD4<Double>] { [start, startHandle, endHandle, end].map { control in SIMD4<Double>(control) } }

    fileprivate var bends: (first: SIMD4<Double>, last: SIMD4<Double>) {
        let points = controls
        return (points[0] - 2 * points[1] + points[2], points[1] - 2 * points[2] + points[3])
    }

    fileprivate func steps(within tolerance: Double, limit: Int) -> Int {
        let pieces = (0.75 * max(simd_length(bends.first), simd_length(bends.last)) / tolerance).squareRoot()
        return min(limit, max(1, Int(exactly: pieces.rounded(.up)) ?? limit))
    }

    fileprivate func stations(steps: Int, rounds: Int) -> [Station] {
        let (points, bends) = (controls, bends)
        let body = (0...steps).map { step -> Station in
            let share = Double(step) / Double(steps)
            func mixed(_ row: [SIMD4<Double>]) -> [SIMD4<Double>] { row.adjacentPairs().map { one, other in simd_mix(one, other, SIMD4(repeating: share)) } }
            let ends = mixed(mixed(points))
            let slope: SIMD4<Double> = 3 * (ends[1] - ends[0])
            let bend = simd_mix(bends.first, bends.last, SIMD4(repeating: share))
            let ways = [slope, share < 0.5 ? bend : -bend, bends.last - bends.first].map { way in simd_make_double3(way) }
            let along = ways.first { way in simd_length_squared(way) > 0 }.map { way in simd_normalize(way) } ?? SIMD3(0, 0, 1)
            let middle = mixed(ends)[0]
            return Station(middle: simd_make_double3(middle), radius: middle.w, along: along, lean: ways[0] == .zero ? 0 : -slope.w / simd_length(slope))
        }
        func cap(_ station: Station, _ turns: ClosedRange<Int>) -> [Station] {
            turns.map { turn in
                let angle: Double = .pi / 2 * Double(turn) / Double(rounds)
                return Station(
                    middle: station.middle + station.along * (station.radius * sin(angle)), radius: abs(turn) == rounds ? 0 : station.radius * cos(angle), along: station.along, lean: sin(angle))
            }
        }
        let stations = cap(body[0], -rounds...(-1)) + body + cap(body[steps], 1...rounds)
        return Array(stations.dropFirst().reductions(stations[0].standing(on: .zero)) { held, station in station.turned(from: held) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportMesh {
    public init(tubes: [CubicTube], sides: Int = 12, within tolerance: Float = 0.001, maximumSegments: Int = 256, from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        let isDrawn = tubes.allSatisfy { tube in tube.controls.allSatisfy { control in control.w > 0 && control.isFinite } }
        let faces = Int(UInt32.max / viewport_section_curve_vertices)
        try RenderingError.require(!tubes.isEmpty && isDrawn && (3...faces / 4).contains(sides) && maximumSegments > 0 && tolerance > 0 && tolerance.isFinite, .parameters)
        let rounds = max(sides / 4, 1)
        let steps = tubes.map { tube in tube.steps(within: Double(tolerance), limit: min(maximumSegments, faces)) }
        let rings = steps.map { steps in steps - 1 + 2 * rounds }
        let (total, limit) = (rings.reduce(0, +), faces / (2 * sides))
        try RenderingError.require(total <= limit, .capacity(total, limit: limit))
        let angles: [Double] = (0..<sides).map { side in 2 * .pi * Double(side) / Double(sides) }
        let circle = angles.map { angle in SIMD2(cos(angle), sin(angle)) }
        let vertices = zip(tubes, steps).flatMap { tube, steps in tube.stations(steps: steps, rounds: rounds).flatMap { station in station.ring(on: circle) } }
        let counts = rings.map { rings in 2 + sides * rings }
        let corners = zip(rings, counts.reductions(0, +)).flatMap { rings, first in Self.faces(around: rings, of: sides, from: first) }
        let isPlain = tubes.allSatisfy { tube in tube.color == .one }
        let colors: [SIMD4<Float>] = isPlain ? [] : zip(tubes, counts).flatMap { tube, count in repeatElement(tube.color, count: count) }
        let parts: [UInt32] = rings.enumerated().flatMap { index, rings in repeatElement(UInt32(index), count: 2 * sides * rings) }
        try self.init(positions: vertices.map(\.place), triangles: corners, normals: vertices.map(\.normal), colors: colors, parts: parts, from: origin, on: device)
    }

    private static func faces(around rings: Int, of sides: Int, from first: Int) -> [UInt32] {
        func corner(_ ring: Int, _ side: Int) -> UInt32 {
            let along: Int = ring > rings ? rings * sides : (ring - 1) * sides + side % sides
            return UInt32(ring == 0 ? first : first + 1 + along)
        }
        return product(0...rings, 0..<sides).flatMap { ring, side -> [UInt32] in
            let near: [UInt32] = ring > 0 ? [corner(ring, side), corner(ring, side + 1), corner(ring + 1, side + 1)] : []
            let far: [UInt32] = ring < rings ? [corner(ring, side), corner(ring + 1, side + 1), corner(ring + 1, side)] : []
            return near + far
        }
    }
}
