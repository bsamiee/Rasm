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
            let level = simd_cross(simd_cross(along, side), along)
            let axis = simd_abs(along)
            let spare = axis.x == axis.min() ? SIMD3<Double>(1, 0, 0) : axis.y == axis.min() ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(0, 0, 1)
            var station = self
            station.aside = simd_length_squared(level) > 0 ? simd_normalize(level) : simd_normalize(spare - along * simd_dot(spare, along))
            return station
        }

        func append(on circle: [SIMD2<Double>], positions: inout OutputSpan<packed_float3>, normals: inout OutputSpan<packed_float3>) throws(RenderingError) {
            let (up, steepness) = (simd_cross(along, aside), max(0, 1 - lean * lean).squareRoot())
            try circle.prefix(radius > 0 ? circle.count : 1).forEach { point throws(RenderingError) in
                let outward = aside * point.x + up * point.y
                let position = SIMD3<Float>(middle + outward * radius)
                let normal = SIMD3<Float>(simd_normalize(outward * steepness + along * lean))
                try RenderingError.require(position.isFinite && normal.isFinite, .parameters)
                positions.append(packed_float3(position))
                normals.append(packed_float3(normal))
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
    fileprivate var controls: [4 of SIMD4<Double>] { [SIMD4(start), SIMD4(startHandle), SIMD4(endHandle), SIMD4(end)] }

    private var bends: (first: SIMD4<Double>, last: SIMD4<Double>) {
        let points = controls
        return (points[0] - 2 * points[1] + points[2], points[1] - 2 * points[2] + points[3])
    }

    fileprivate func steps(within tolerance: Double, limit: Int, budget: Int) throws(RenderingError) -> Int {
        let bends = bends
        let wanted = (0.75 * max(simd_length(bends.first), simd_length(bends.last)) / tolerance).squareRoot().rounded(.up)
        try RenderingError.require(wanted <= Double(budget) || limit <= budget, .capacity(limit, limit: budget))
        return min(limit, max(1, Int(exactly: wanted) ?? limit))
    }

    fileprivate func stations(steps: Int, rounds: Int) -> some Sequence<Station> {
        let (points, bends) = (controls, bends)
        func station(_ step: Int) -> Station {
            let share = Double(step) / Double(steps)
            func mix(_ left: SIMD4<Double>, _ right: SIMD4<Double>) -> SIMD4<Double> { simd_mix(left, right, SIMD4(repeating: share)) }
            let bridge = mix(points[1], points[2])
            let first = mix(mix(points[0], points[1]), bridge)
            let last = mix(bridge, mix(points[2], points[3]))
            let middle = mix(first, last)
            let slope: SIMD4<Double> = 3 * (last - first)
            let bend = mix(bends.first, bends.last)
            let ways: [3 of SIMD3<Double>] = [simd_make_double3(slope), simd_make_double3(share < 0.5 ? bend : -bend), simd_make_double3(bends.last - bends.first)]
            let along = ways.indices.first { index in ways[index] != .zero }.map { index in simd_normalize(ways[index]) } ?? SIMD3(0, 0, 1)
            return Station(middle: simd_make_double3(middle), radius: middle.w, along: along, lean: ways[0] == .zero ? 0 : -slope.w / simd_length(slope))
        }
        func cap(_ station: Station, _ turn: Int) -> Station {
            let angle: Double = .pi / 2 * Double(turn) / Double(rounds)
            return Station(
                middle: station.middle + station.along * (station.radius * sin(angle)), radius: abs(turn) == rounds ? 0 : station.radius * cos(angle), along: station.along, lean: sin(angle))
        }
        let (start, end) = (station(0), station(steps))
        let head = ((1 - rounds)...0).lazy.map { turn in turn == 0 ? start : cap(start, turn) }
        let body = (1..<steps).lazy.map(station)
        let tail = (0...rounds).lazy.map { turn in turn == 0 ? end : cap(end, turn) }
        return chain(head, chain(body, tail)).lazy.reductions(cap(start, -rounds).standing(on: SIMD3(across))) { held, station in station.turned(from: held) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportMesh {
    public init(
        tubes: [CubicTube], sides: Int = 12, capSegments: Int? = nil, within tolerance: Float = 0.001, maximumSegments: Int = 256, from origin: SIMD3<Double> = .zero, on device: any MTLDevice
    ) throws(RenderingError) {
        let isDrawn = tubes.allSatisfy { tube in
            let controls = tube.controls
            return controls.indices.allSatisfy { index in controls[index].w > 0 && controls[index].isFinite } && SIMD4<Float16>(tube.color).isFinite && tube.across.isFinite
        }
        let faces = min(Int(UInt32.max / viewport_section_curve_vertices), device.maxBufferLength / MemoryLayout<UInt32>.stride / 3)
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
        let circle = (0..<sides).map { side in
            let angle: Double = 2 * .pi * Double(side) / Double(sides)
            return SIMD2(cos(angle), sin(angle))
        }
        let (points, triangles) = (poles + sides * total, 2 * sides * total)
        let normals = try device.buffer(of: packed_float3.self, count: points, options: .storageModeShared, label: "Viewport.Normals")
        let positions = try device.buffer(writing: points, as: packed_float3.self, label: "Viewport.Positions") { positions throws(RenderingError) in
            try unsafe normals.initialize(as: packed_float3.self) { directions throws(RenderingError) in
                try zip(tubes, steps).forEach { tube, count throws(RenderingError) in
                    try tube.stations(steps: count, rounds: rounds).forEach { station throws(RenderingError) in try station.append(on: circle, positions: &positions, normals: &directions) }
                }
            }
        }
        let counts = rings.map { rings in 2 + sides * rings }
        let corners = try device.buffer(writing: 3 * triangles, as: UInt32.self, label: "Viewport.Triangles") { output in
            zip(rings, counts.reductions(0, +)).forEach { rings, first in
                func corner(_ ring: Int, _ side: Int) -> UInt32 {
                    let along: Int = ring > rings ? rings * sides : (ring - 1) * sides + side % sides
                    return UInt32(ring == 0 ? first : first + 1 + along)
                }
                (0..<(2 * rings)).forEach { half in
                    let ring = (half + 1) / 2
                    (0..<sides).forEach { side in
                        let a = corner(ring, side)
                        let b = corner(ring + 1, side + 1)
                        output.append(a)
                        output.append(half.isMultiple(of: 2) ? b : corner(ring, side + 1))
                        output.append(half.isMultiple(of: 2) ? corner(ring + 1, side) : b)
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
