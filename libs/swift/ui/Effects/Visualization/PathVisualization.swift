internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI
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

    public init(_ points: [Point]) { self.init(points, location: \.location) { point, _ in point.radius } }

    public init(bezier: VectorSegment, startRadius: Float, endRadius: Float, tolerance: Float = 0.25) {
        let point = { (position: SIMD2<Float>) in CGPoint(x: CGFloat(position.x), y: CGFloat(position.y)) }
        let path = Path { path in
            switch bezier {
            case .line(let a, let b):
                path.move(to: point(a))
                path.addLine(to: point(b))
            case .quadratic(let a, let b, let c):
                path.move(to: point(a))
                path.addQuadCurve(to: point(c), control: point(b))
            case .cubic(let a, let b, let c, let d):
                path.move(to: point(a))
                path.addCurve(to: point(d), control1: point(b), control2: point(c))
            }
        }
        let threshold = tolerance.isFinite && tolerance > 0 ? CGFloat(tolerance) : 0.25
        var nodes: [SIMD2<Float>] = []
        Path(path.cgPath.flattened(threshold: threshold)).forEach { element in
            switch element {
            case .move(let position), .line(let position): nodes.append(SIMD2(Float(position.x), Float(position.y)))
            default: ()
            }
        }
        self.init(nodes, location: \.self) { _, fraction in max(0, startRadius + (endRadius - startRadius) * fraction) }
    }

    private init<Sample>(_ samples: [Sample], location: KeyPath<Sample, SIMD2<Float>>, radius: (Sample, Float) -> Float) {
        let distances = samples.adjacentPairs().lazy.map { first, second in simd_distance(first[keyPath: location], second[keyPath: location]) }
        let arc: [Float] = distances.reductions(Float.zero, +)
        let total = max(arc.last ?? 0, Float.leastNormalMagnitude)
        let vertices = samples.indices.compactMap { index -> SIMD4<Float>? in
            let sample = samples[index]
            let position = sample[keyPath: location]
            let distance = arc[index]
            return index + 1 < samples.count && arc[index + 1] == distance ? nil : SIMD4(position.x, position.y, radius(sample, distance / total), distance)
        }
        self.vertices = vertices
        let low = vertices.reduce(SIMD2<Float>(repeating: .infinity)) { held, p in simd_min(held, p.lowHalf - p.z) }
        let high = vertices.reduce(SIMD2<Float>(repeating: -.infinity)) { held, p in simd_max(held, p.lowHalf + p.z) }
        bounds = vertices.isEmpty ? .zero : SIMD4(low.x, low.y, high.x - low.x, high.y - low.y)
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
                ] + [medium.uniforms.grain, medium.uniforms.paper]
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

    public static func draw(_ tracks: [Track], into target: any MTLTexture, substrate: DryMedium.Substrate? = nil, load: MTLLoadAction = .load) throws(RenderingError) -> Pass {
        try VisualizationStorage.check(target, reading: [substrate?.height].compactMap(\.self), usage: .renderTarget)
        let active = tracks.filter { track in !track.geometry.vertices.isEmpty && track.geometry.length.isFinite }
        let count = active.map { track in UInt64(track.geometry.vertices.count) }.reduce(UInt64(0), +)
        try RenderingError.require(count <= UInt64(UInt32.max), .capacity(Int(clamping: count), limit: Int(UInt32.max)))
        let layout = active.reduce(into: (offset: UInt32(0), table: [SIMD4<Float>]())) { state, track in
            let end = state.offset + UInt32(track.geometry.vertices.count)
            state.table.append(contentsOf: track.packed(with: SIMD2(state.offset, end)))
            state.offset = end
        }
        let pieces = active.enumerated().reduce(into: (offset: UInt32(0), table: [SIMD2<UInt32>]())) { state, entry in
            let end = state.offset + UInt32(entry.element.geometry.vertices.count)
            let path = UInt32(entry.offset)
            state.table.append(contentsOf: (state.offset..<max(state.offset + 1, end - 1)).map { vertex in SIMD2(path, vertex) } + [SIMD2(path, .max)])
            state.offset = end
        }
        let paths = Pass.Argument.buffer(try VisualizationStorage.shared(layout.table, on: target.device, label: "StrokeStyles"))
        let vertices = Pass.Argument.buffer(try VisualizationStorage.shared(active.flatMap(\.geometry.vertices), on: target.device, label: "StrokeVertices"))
        let marks = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: target.width, height: target.height, mipmapped: false)
        marks.storageMode = .memoryless
        marks.usage = .renderTarget
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = target
        descriptor.colorAttachments[0].loadAction = load
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[1].texture = try VisualizationStorage.texture(marks, on: target.device, label: "StrokeMarks")
        descriptor.colorAttachments[1].loadAction = .clear
        descriptor.colorAttachments[1].storeAction = .dontCare
        let draw = Pass.RenderCommand.draw(
            .functions(vertex: "stroke_vertex", fragment: "stroke_draw", library: .bundle(EffectLibrary.bundle), constants: [0: .bool(substrate != nil)]),
            .primitives(.triangleStrip, vertexCount: 4, instances: pieces.table.count),
            vertexArguments: [
                "paths": paths, "extent": .value(VisualizationStorage.extent(target)), "vertices": vertices,
                "pieces": .buffer(try VisualizationStorage.shared(pieces.table, on: target.device, label: "StrokePieces"))
            ], fragmentArguments: ["paths": paths, "vertices": vertices].merging(substrate?.arguments ?? [:], uniquingKeysWith: { first, _ in first }))
        return .render(descriptor: descriptor, label: "Strokes", active.isEmpty ? [] : [draw])
    }
}
