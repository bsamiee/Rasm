internal import Algorithms
public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct PlotStroke: Sendable {
    public struct Point: Sendable {
        public let location: SIMD2<Float>
        public let radius: Float

        public init(_ location: SIMD2<Float>, radius: Float) {
            precondition(location.x.isFinite && location.y.isFinite && radius.isFinite && radius >= 0)
            self.location = location
            self.radius = radius
        }
    }

    fileprivate let vertices: [SIMD4<Float>]
    fileprivate let bounds: SIMD4<Float>

    public var length: Float { vertices.last?.w ?? 0 }

    public init(_ points: [Point]) {
        let vertices = points.reduce(into: [SIMD4<Float>]()) { output, point in
            let distance = output.last.map { last in simd_distance(last.lowHalf, point.location) } ?? 0
            let arc = (output.last?.w ?? 0) + distance
            let vertex = SIMD4(point.location.x, point.location.y, point.radius, arc)
            switch output.last {
            case let last? where last.w == arc: output[output.count - 1] = vertex
            default: output.append(vertex)
            }
        }
        self.vertices = vertices
        let low = vertices.reduce(SIMD2<Float>(repeating: .infinity)) { held, p in simd_min(held, p.lowHalf - p.z) }
        let high = vertices.reduce(SIMD2<Float>(repeating: -.infinity)) { held, p in simd_max(held, p.lowHalf + p.z) }
        bounds = vertices.isEmpty ? .zero : SIMD4(low.x, low.y, high.x - low.x, high.y - low.y)
    }

    public init(bezier: VectorSegment, startRadius: Float, endRadius: Float, tolerance: Float = 0.25) {
        let threshold = tolerance.isFinite ? max(tolerance, 0.01) : 0.25
        let nodes: [SIMD2<Float>] =
            switch bezier {
            case .line(let a, let b): [a, b]
            case .quadratic(let a, let b, let c): Self.flatten(a, (a + 2 * b) / 3, (c + 2 * b) / 3, c, tolerance: threshold, depth: 12) + [c]
            case .cubic(let a, let b, let c, let d): Self.flatten(a, b, c, d, tolerance: threshold, depth: 12) + [d]
            }
        let arc = Array(nodes.adjacentPairs().lazy.map { simd_distance($0.0, $0.1) }.reductions(0, +))
        let total = max(arc.last ?? 0, Float.leastNormalMagnitude)
        self.init(zip(nodes, arc).map { location, distance in Point(location, radius: max(0, startRadius + (endRadius - startRadius) * (distance / total))) })
    }

    // --- [CURVES]

    private static func flatten(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>, tolerance: Float, depth: Int) -> [SIMD2<Float>] {
        let chord = simd_distance(a, d)
        let control = simd_distance(a, b) + simd_distance(b, c) + simd_distance(c, d)
        let deviation = max(simd_distance(b, (2 * a + d) / 3), simd_distance(c, (a + 2 * d) / 3))
        return switch max(deviation, control - chord) {
        case let error where error > tolerance && depth > 0: subdivided(a, b, c, d, tolerance: tolerance, depth: depth - 1)
        default: [a]
        }
    }

    private static func subdivided(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>, tolerance: Float, depth: Int) -> [SIMD2<Float>] {
        let ab = (a + b) * 0.5
        let bc = (b + c) * 0.5
        let cd = (c + d) * 0.5
        let p = (ab + bc) * 0.5
        let q = (bc + cd) * 0.5
        let mid = (p + q) * 0.5
        return flatten(a, ab, p, mid, tolerance: tolerance, depth: depth) + flatten(mid, q, cd, d, tolerance: tolerance, depth: depth)
    }
}

public enum PathVisualization: Sendable {
    public enum Treatment: Sendable {
        case reveal(progress: Float, color: SIMD4<Float>)
        case pigment(medium: DryMedium, pressureRadius: Float, tilt: SIMD2<Float>, progress: Float = 1)
        case link(color: SIMD4<Float>, highlight: SIMD4<Float>, spacing: Float, pulseLength: Float, speed: Float, time: Float, arrow: SIMD2<Float>, reducedMotion: Bool = false)
    }

    public struct Track: Sendable {
        public let geometry: PlotStroke
        public let treatment: Treatment

        public init(_ geometry: PlotStroke, treatment: Treatment) {
            self.geometry = geometry
            self.treatment = treatment
        }

        fileprivate func packed(with span: SIMD2<UInt32>) -> [SIMD4<Float>] {
            let bounds = geometry.bounds
            let load = SIMD2(Float(bitPattern: span.x), Float(bitPattern: span.y))
            switch treatment {
            case .reveal(let progress, let color): return [bounds + SIMD4(-1, -1, 2, 2), SIMD4(load.x, load.y, 0, 0), SIMD4(VisualizationStorage.unit(progress), 0, 0, 0), color, .zero, .zero, .zero]
            case .pigment(let medium, let radius, let tilt, let progress):
                return [
                    bounds + SIMD4(-1, -1, 2, 2), SIMD4(load.x, load.y, 0, 0), SIMD4(VisualizationStorage.unit(progress), -1, max(0.001, radius), Float(bitPattern: medium.seed)), medium.color,
                    SIMD4(tilt.x, tilt.y, 0, 0)
                ] + medium.uniforms
            case .link(let color, let highlight, let spacing, let pulseLength, let speed, let time, let arrow, let reduced):
                let repeatLength = spacing.isFinite ? max(spacing, 1) : 1
                let travel = Double(speed) * Double(time)
                let phase = travel.isFinite ? Float(travel.truncatingRemainder(dividingBy: Double(repeatLength))) : 0
                let extent = max(arrow.x, arrow.y, 0) + 1
                let pulse = reduced ? 0 : min(max(pulseLength, 0), repeatLength)
                return [
                    bounds + SIMD4(-extent, -extent, 2 * extent, 2 * extent), SIMD4(load.x, load.y, max(0, arrow.x), max(0, arrow.y)), SIMD4(-1, repeatLength, pulse, phase), color, highlight, .zero,
                    .zero
                ]
            }
        }
    }

    public static func draw(_ tracks: [Track], into target: any MTLTexture, load: MTLLoadAction = .load) throws(DomainError<MetalPipelineReason>) -> Pass {
        try VisualizationStorage.check(target, reading: [], usage: .renderTarget)
        let active = tracks.filter { track in !track.geometry.vertices.isEmpty && track.geometry.length.isFinite }
        let count = active.map { track in UInt64(track.geometry.vertices.count) }.reduce(UInt64(0), +)
        try VisualizationStorage.require(count <= UInt64(UInt32.max), "Stroke vertices exceed the GPU index range")
        let layout = active.reduce(into: (offset: UInt32(0), table: [SIMD4<Float>]())) { state, track in
            let end = state.offset + UInt32(track.geometry.vertices.count)
            state.table.append(contentsOf: track.packed(with: SIMD2(state.offset, end)))
            state.offset = end
        }
        return Pass(
            vertex: "path_strip_vertex", fragment: "stroke_draw", into: target, vertexCount: 4, primitive: .triangleStrip, instances: active.count, blend: .premultipliedAlpha, load: load,
            [
                "paths": .buffer(try VisualizationStorage.shared(layout.table, on: target.device, label: "StrokeStyles")), "extent": .value(VisualizationStorage.extent(target)),
                "vertices": .buffer(try VisualizationStorage.shared(active.flatMap(\.geometry.vertices), on: target.device, label: "StrokeVertices"))
            ])
    }
}
