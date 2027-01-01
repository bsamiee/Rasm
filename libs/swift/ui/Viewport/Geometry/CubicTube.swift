internal import Algorithms
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CubicTube: Equatable, Sendable {
    fileprivate struct Station {
        let middle: SIMD3<Double>
        let radius: Double
        let along: SIMD3<Double>
        let normal: SIMD2<Double>
        var aside: SIMD3<Double> = .zero

        func turned(from earlier: Self) -> Self {
            func mirrored(_ way: SIMD3<Double>, across normal: SIMD3<Double>) -> SIMD3<Double> { normal == .zero ? way : way - 2 * simd_project(way, normal) }
            let step = middle - earlier.middle
            let bend = along - mirrored(earlier.along, across: step)
            return standing(on: mirrored(mirrored(earlier.aside, across: step), across: bend))
        }

        func standing(on side: SIMD3<Double>) -> Self {
            let level = simd_cross(simd_cross(along, side), along)
            func perpendicular() -> SIMD3<Double> {
                let axis = simd_abs(along)
                let spare = axis.x == axis.min() ? SIMD3<Double>(1, 0, 0) : axis.y == axis.min() ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(0, 0, 1)
                return spare - simd_project(spare, along)
            }
            var station = self
            station.aside = simd_normalize(level == .zero ? perpendicular() : level)
            return station
        }

        func append(on circle: [SIMD2<Double>], positions: inout OutputSpan<packed_float3>, normals: inout OutputSpan<packed_float3>) throws(RenderingError) {
            let up = simd_cross(along, aside)
            try circle.prefix(radius > 0 ? circle.count : 1).forEach { point throws(RenderingError) in
                let outward = aside * point.x + up * point.y
                let position = SIMD3<Float>(middle + outward * radius)
                let direction = SIMD3<Float>(outward * normal.x + along * normal.y)
                try RenderingError.require(position.isFinite && direction.isFinite, .parameters)
                positions.append(packed_float3(position))
                normals.append(packed_float3(direction))
            }
        }
    }

    public var start: SIMD4<Float>
    public var startHandle: SIMD4<Float>
    public var endHandle: SIMD4<Float>
    public var end: SIMD4<Float>
    public var color: SIMD4<Float> = .one
    public var across: SIMD3<Float> = .zero
}

extension CubicTube {
    var controls: [4 of SIMD4<Float>] { [start, startHandle, endHandle, end] }

    var hasValidControls: Bool {
        let points = controls
        return points.indices.allSatisfy { index in points[index].isFinite && points[index].w > 0 }
    }

    private var curve: (points: [4 of SIMD4<Double>], first: SIMD4<Double>, last: SIMD4<Double>) {
        let controls = controls
        let points: [4 of SIMD4<Double>] = InlineArray { index in SIMD4<Double>(controls[index]) }
        return (points, points[0] - 2 * points[1] + points[2], points[1] - 2 * points[2] + points[3])
    }

    fileprivate func steps(within tolerance: Double, limit: Int, budget: Int) throws(RenderingError) -> Int {
        let curve = curve
        let wanted = (0.75 * max(simd_length(curve.first), simd_length(curve.last)) / tolerance).squareRoot().rounded(.up)
        try RenderingError.require(wanted <= Double(budget) || limit <= budget, .capacity(limit, limit: budget))
        return min(limit, max(1, Int(exactly: wanted) ?? limit))
    }

    fileprivate func stations(steps: Int, cap: [SIMD2<Double>]) -> some Sequence<Station> {
        let (points, firstBend, lastBend) = curve
        func station(_ step: Int) -> Station {
            let share = Double(step) / Double(steps)
            func mix(_ left: SIMD4<Double>, _ right: SIMD4<Double>) -> SIMD4<Double> { simd_mix(left, right, SIMD4(repeating: share)) }
            let bridge = mix(points[1], points[2])
            let first = mix(mix(points[0], points[1]), bridge)
            let last = mix(bridge, mix(points[2], points[3]))
            let middle = mix(first, last)
            let slope = last - first
            let tangent = simd_make_double3(slope)
            let speed = simd_length(tangent)
            func stoppedTangent() -> SIMD3<Double> {
                let bend = simd_make_double3(mix(firstBend, lastBend))
                let turns: [2 of SIMD3<Double>] = [share < 0.5 ? bend : -bend, simd_make_double3(lastBend - firstBend)]
                return turns.indices.first { index in turns[index] != .zero }.map { index in simd_normalize(turns[index]) } ?? SIMD3(0, 0, 1)
            }
            let (along, normal) = speed > 0 ? (tangent / speed, simd_normalize(SIMD2(speed, -slope.w))) : (stoppedTangent(), SIMD2<Double>(1, 0))
            return Station(middle: simd_make_double3(middle), radius: middle.w, along: along, normal: normal)
        }
        func rounded(_ station: Station, _ point: SIMD2<Double>) -> Station {
            Station(middle: station.middle + station.along * (station.radius * point.y), radius: station.radius * point.x, along: station.along, normal: point)
        }
        let (start, end) = (station(0), station(steps))
        let head = (0..<cap.count).reversed().lazy.map { turn in turn == 0 ? start : rounded(start, SIMD2(cap[turn - 1].x, -cap[turn - 1].y)) }
        let body = (1..<steps).lazy.map(station)
        let tail = (0...cap.count).lazy.map { turn in turn == 0 ? end : rounded(end, cap[turn - 1]) }
        let rings = chain(head, chain(body, tail))
        return rings.lazy.reductions(rounded(start, SIMD2(0, -1)).standing(on: SIMD3(across))) { held, station in station.turned(from: held) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportMesh {
    public init(
        tubes: [CubicTube], sides: Int = 12, capSegments: Int? = nil, within tolerance: Float = 0.001, maximumSegments: Int = 256, from origin: SIMD3<Double> = .zero, on device: any MTLDevice
    ) throws(RenderingError) {
        let isDrawn = tubes.allSatisfy { tube in tube.hasValidControls && SIMD4<Float16>(tube.color).isFinite && tube.across.isFinite }
        let faces = min(Int(UInt32.max / viewport_section_curve_vertices), device.maxBufferLength / MemoryLayout<[3 of UInt32]>.stride)
        let vertices = min(Int(viewport_turning) - 1, device.maxBufferLength / MemoryLayout<packed_float3>.stride)
        try RenderingError.require(!tubes.isEmpty && origin.isFinite && isDrawn && (3...faces / 4).contains(sides) && maximumSegments > 0 && tolerance > 0 && tolerance.isFinite, .parameters)
        let rounds = capSegments ?? max(sides / 4, 1)
        try RenderingError.require((1...faces / 2).contains(rounds), .parameters)
        let poles = 2 * tubes.count
        let limit = min(faces / 2 / sides, (vertices - poles) / sides)
        try RenderingError.require(limit / (2 * rounds) >= tubes.count, .capacity(tubes.count, limit: max(0, limit / (2 * rounds))))
        let budget = limit - 2 * rounds + 1
        let steps = try tubes.map { tube throws(RenderingError) in try tube.steps(within: Double(tolerance), limit: maximumSegments, budget: budget) }
        let rings = steps.lazy.map { steps in steps - 1 + 2 * rounds }
        let total = rings.reduce(0) { total, next in min(limit + 1, total + next) }
        try RenderingError.require(total <= limit, .capacity(total, limit: limit))
        func direction(_ halfTurns: Double) -> SIMD2<Double> { sinpi(SIMD2(halfTurns + 0.5, halfTurns)) }
        let circle = (0..<sides).map { side in direction(2 * Double(side) / Double(sides)) }
        let cap = (1...rounds).map { turn in turn == rounds ? SIMD2(0, 1) : direction(Double(turn) / Double(2 * rounds)) }
        let (points, triangles) = (poles + sides * total, 2 * sides * total)
        let normals = try device.buffer(of: packed_float3.self, count: points, options: .storageModeShared, label: "Viewport.Normals")
        let positions = try device.buffer(writing: points, as: packed_float3.self, label: "Viewport.Positions") { positions throws(RenderingError) in
            try unsafe normals.initialize(as: packed_float3.self) { directions throws(RenderingError) in
                try zip(tubes, steps).forEach { tube, count throws(RenderingError) in
                    try tube.stations(steps: count, cap: cap).forEach { station throws(RenderingError) in try station.append(on: circle, positions: &positions, normals: &directions) }
                }
            }
        }
        let counts = rings.map { rings in 2 + sides * rings }
        let corners = try device.buffer(writing: triangles, as: [3 of UInt32].self, label: "Viewport.Triangles") { output in
            zip(rings, counts.reductions(0, +)).forEach { rings, first in
                func corner(_ ring: Int, _ side: Int) -> UInt32 {
                    let local = (ring - 1) * sides + side % sides
                    return UInt32(first + 1 + min(rings * sides, max(-1, local)))
                }
                (0..<(2 * rings)).forEach { half in
                    let (ring, upper) = ((half + 1) / 2, half.isMultiple(of: 2))
                    (0..<sides).forEach { side in
                        let a = corner(ring, side)
                        let b = corner(ring + 1, side + 1)
                        output.append(upper ? [a, b, corner(ring + 1, side)] : [a, corner(ring, side + 1), b])
                    }
                }
            }
        }
        let plain = tubes.allSatisfy { tube in tube.color == .one }
        let colors =
            try plain
            ? nil
            : device.buffer(writing: points, as: SIMD4<Float16>.self, label: "Viewport.Colors") { output in
                zip(tubes, counts).forEach { tube, count in output.append(repeating: SIMD4<Float16>(tube.color), count: count) }
            }
        let parts = try device.buffer(writing: triangles, as: UInt32.self, label: "Viewport.Parts") { output in
            rings.enumerated().forEach { index, rings in output.append(repeating: UInt32(index), count: 2 * sides * rings) }
        }
        try self.init(
            positions: positions, triangles: corners, normals: normals, colors: colors, parts: (parts, UInt32(tubes.count - 1)), byVertex: colors == nil ? .normals : [.normals, .colors], from: origin)
    }
}
