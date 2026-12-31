internal import Algorithms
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
            let level = side - along * simd_dot(side, along)
            let axis = simd_abs(along)
            let spare = axis.x == axis.min() ? SIMD3<Double>(1, 0, 0) : axis.y == axis.min() ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(0, 0, 1)
            var station = self
            station.aside = simd_length_squared(level) > 0 ? simd_normalize(level) : simd_normalize(spare - along * simd_dot(spare, along))
            return station
        }

        func append(on circle: [SIMD2<Double>], positions: inout OutputSpan<packed_float3>, normals: inout OutputSpan<packed_float3>) {
            let (up, steepness) = (simd_cross(along, aside), max(0, 1 - lean * lean).squareRoot())
            (radius > 0 ? circle : [.zero]).forEach { point in
                let outward = aside * point.x + up * point.y
                positions.append(packed_float3(SIMD3<Float>(middle + outward * radius)))
                normals.append(packed_float3(SIMD3<Float>(simd_normalize(outward * steepness + along * lean))))
            }
        }
    }

    public var start: SIMD4<Float>
    public var startHandle: SIMD4<Float>
    public var endHandle: SIMD4<Float>
    public var end: SIMD4<Float>
    public var color: SIMD4<Float> = .one
}

extension CubicTube {
    fileprivate var controls: [SIMD4<Double>] { [start, startHandle, endHandle, end].map { control in SIMD4<Double>(control) } }

    fileprivate var bends: (first: SIMD4<Double>, last: SIMD4<Double>) {
        let points = controls
        return (points[0] - 2 * points[1] + points[2], points[1] - 2 * points[2] + points[3])
    }

    fileprivate func steps(within tolerance: Double, limit: Int, budget: Int) throws(RenderingError) -> Int {
        let bends = bends
        let wanted = (0.75 * max(simd_length(bends.first), simd_length(bends.last)) / tolerance).squareRoot().rounded(.up)
        try RenderingError.require(wanted <= Double(budget) || limit <= budget, .capacity(limit, limit: budget))
        return min(limit, max(1, Int(exactly: wanted) ?? limit))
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
        let isDrawn = tubes.allSatisfy { tube in tube.controls.allSatisfy { control in control.w > 0 && control.isFinite } && SIMD4<Float16>(tube.color).isFinite }
        let faces = min(Int(UInt32.max / viewport_section_curve_vertices), device.maxBufferLength / MemoryLayout<UInt32>.stride / 3)
        let vertices = min(Int(viewport_turning) - 1, device.maxBufferLength / MemoryLayout<packed_float3>.stride)
        try RenderingError.require(!tubes.isEmpty && origin.isFinite && isDrawn && (3...faces / 4).contains(sides) && maximumSegments > 0 && tolerance > 0 && tolerance.isFinite, .parameters)
        let rounds = max(sides / 4, 1)
        let poles = 2 * tubes.count
        let limit = min(faces / 2 / sides, (vertices - poles) / sides)
        try RenderingError.require(limit / (2 * rounds) >= tubes.count, .capacity(tubes.count, limit: max(0, limit / (2 * rounds))))
        let budget = limit - 2 * rounds + 1
        let steps = try tubes.map { tube throws(RenderingError) in try tube.steps(within: Double(tolerance), limit: maximumSegments, budget: budget) }
        let rings = steps.map { steps in steps - 1 + 2 * rounds }
        let total = rings.reduce(0) { total, next in min(limit + 1, total + next) }
        try RenderingError.require(total <= limit, .capacity(total, limit: limit))
        let angles: [Double] = (0..<sides).map { side in 2 * .pi * Double(side) / Double(sides) }
        let circle = angles.map { angle in SIMD2(cos(angle), sin(angle)) }
        let (points, triangles) = (poles + sides * total, 2 * sides * total)
        let normals = try device.buffer(of: packed_float3.self, count: points, options: .storageModeShared, label: "Viewport.Normals")
        let positions = try device.buffer(writing: points, as: packed_float3.self, label: "Viewport.Positions") { positions throws(RenderingError) in
            try unsafe normals.initialize(as: packed_float3.self) { directions throws(RenderingError) in
                zip(tubes, steps).forEach { tube, count in tube.stations(steps: count, rounds: rounds).forEach { station in station.append(on: circle, positions: &positions, normals: &directions) } }
                let finite = positions.indices.allSatisfy { index in SIMD3<Float>(positions[index]).isFinite && SIMD3<Float>(directions[index]).isFinite }
                try RenderingError.require(finite, .parameters)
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
        var body = viewport_body(positions: positions.gpuAddress)
        (body.triangles, body.parts, body.normals, body.colors) = (corners.gpuAddress, parts.gpuAddress, normals.gpuAddress, colors?.gpuAddress ?? 0)
        (body.fill, body.by_vertex) = (.solid, colors == nil ? .normals : [.normals, .colors])
        try unsafe self.init(
            body, vertices: points, triangles: triangles, materials: 0, largestSlot: 0, largestPart: UInt32(tubes.count - 1), origin: origin,
            buffers: [positions, corners, parts, normals, colors].compactMap(\.self))
    }
}
