internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI
public import Vector
public import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct PlotStroke: Sendable {
    public struct Point: Sendable {
        public let location: SIMD2<Float>
        public let radius: Float

        public init(_ location: SIMD2<Float>, radius: Float) {
            self.location = location
            self.radius = max(radius, 0)
        }
    }

    fileprivate let vertices: [SIMD4<Float>]
    fileprivate let bounds: SIMD4<Float>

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

    private init<Sample>(_ given: [Sample], location: KeyPath<Sample, SIMD2<Float>>, radius: (Sample, Float) -> Float) {
        let samples = given.filter { sample in
            let position = sample[keyPath: location]
            return position.x.isFinite && position.y.isFinite && radius(sample, 0).isFinite
        }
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
        bounds =
            vertices.first.map { start in
                let extent = vertices.dropFirst().reduce((low: start.lowHalf - start.z, high: start.lowHalf + start.z)) { held, point in
                    (simd_min(held.low, point.lowHalf - point.z), simd_max(held.high, point.lowHalf + point.z))
                }
                return SIMD4(lowHalf: extent.low, highHalf: extent.high - extent.low)
            } ?? .zero
    }

    public var length: Float { vertices.last?.w ?? 0 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum PathVisualization: Sendable {
    public enum Treatment: Sendable {
        case reveal(progress: Float, color: SIMD4<Float>)
        case pigment(medium: vector_medium, color: SIMD4<Float>, pressureRadius: Float, tilt: SIMD2<Float> = .zero, progress: Float = 1)
        case link(
            color: SIMD4<Float>, highlight: SIMD4<Float>, spacing: Float, pulseLength: Float, speed: Float, time: Float, arrow: SIMD2<Float>, reducedMotion: Bool = false, pulseFeather: Float = 1,
            arrowApex: Float = 0.5)
    }

    @MemberwiseInit(.public) public struct Track: Sendable {
        @Init(label: "_") public let geometry: PlotStroke
        public let treatment: Treatment

        fileprivate func record(over span: SIMD2<UInt32>) -> shader_stroke_track {
            let bounds = geometry.bounds
            var track = shader_stroke_track()
            (track.vertices, track.progress, track.spacing, track.arrow_apex) = (span, 1, 1, 0)
            func grown(by extent: Float) { (track.origin, track.size) = (bounds.lowHalf - extent, bounds.highHalf + 2 * extent) }
            switch treatment {
            case .reveal(let progress, let color):
                grown(by: 1)
                (track.color, track.progress) = (color, RasterVisualization.unit(progress))
            case .pigment(_, let color, let radius, let tilt, let progress):
                grown(by: 1)
                (track.color, track.tilt) = (color, tilt)
                (track.pressure_radius, track.progress) = (max(0.001, radius), RasterVisualization.unit(progress))
            case .link(let color, let highlight, let spacing, let pulseLength, let speed, let time, let arrow, let reduced, let feather, let apex):
                let repeatLength = spacing.isFinite ? max(spacing, 1) : 1
                let travel = Double(speed) * Double(time)
                let tip = arrow.x.isFinite && arrow.y.isFinite ? simd_max(arrow, .zero) : .zero
                let cut: Float = apex.isFinite ? min(max(apex, -1), 1) : 0
                grown(by: simd_length(SIMD2(2 * tip.x, (1 + abs(cut)) * tip.y)) + 1)
                (track.color, track.highlight, track.arrow, track.arrow_apex) = (color, highlight, tip, cut)
                (track.spacing, track.pulse_length) = (repeatLength, reduced ? 0 : min(max(pulseLength, 0), repeatLength))
                track.pulse_phase = travel.isFinite ? Float(travel.truncatingRemainder(dividingBy: Double(repeatLength))) : 0
                track.pulse_feather = feather.isFinite ? max(0, feather) : 1
            }
            return track
        }

        fileprivate var medium: vector_medium {
            switch treatment {
            case .pigment(let medium, _, _, _, _): medium
            case .reveal, .link: vector_medium()
            }
        }
    }

    public static func draw(
        _ tracks: [Track], into target: any MTLTexture, page: vector_page = vector_page(), heights: (any MTLTexture)? = nil, load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        let active = tracks.filter { track in !track.geometry.vertices.isEmpty && track.geometry.length.isFinite }
        let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
        switch active.first {
        case nil: return .render(descriptor: descriptor, label: "Strokes")
        case .some: ()
        }
        let points = active.map(\.geometry.vertices)
        let spans = try RasterVisualization.spans(points)
        let layout = zip(active, spans).map { track, span in track.record(over: span) }
        let pieces = spans.enumerated().flatMap { index, span -> [shader_stroke_piece] in
            let path = UInt32(index)
            return (span.x..<max(span.x + 1, span.y - 1)).map { vertex in shader_stroke_piece(track: path, vertex_index: vertex) } + [shader_stroke_piece(track: path, vertex_index: .max)]
        }
        let marked = points.joined().map { point in shader_stroke_vertex(at: point.lowHalf, radius: point.z, along: point.w) }
        let paths = Pass.Argument.buffer(try target.device.buffer(copying: layout.span, label: "StrokeStyles"))
        let vertices = Pass.Argument.buffer(try target.device.buffer(copying: marked.span, label: "StrokeVertices"))
        let media = Pass.Argument.buffer(try target.device.buffer(copying: active.map(\.medium).span, label: "StrokeMedia"))
        let marks = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: target.width, height: target.height, mipmapped: false)
        marks.storageMode = .memoryless
        marks.usage = .renderTarget
        descriptor.colorAttachments[1].texture = try target.device.texture(marks, label: "StrokeMarks")
        descriptor.colorAttachments[1].loadAction = .clear
        descriptor.colorAttachments[1].storeAction = .dontCare
        let draw = Pass.RenderCommand.draw(
            .functions(vertex: "stroke_vertex", fragment: "stroke_fragment", library: .bundle(EffectLibrary.bundle)),
            .primitives(.triangleStrip, vertexCount: 4, instances: pieces.count),
            vertexBindings: [.buffer(3): .value(RasterVisualization.extent(target)), .buffer(2): .buffer(try target.device.buffer(copying: pieces.span, label: "StrokePieces"))],
            fragmentBindings: [.texture(0): .texture(heights), .buffer(2): media, .buffer(3): .value(page)], sharedBindings: [.buffer(0): paths, .buffer(1): vertices])
        return .render(descriptor: descriptor, label: "Strokes") { draw }
    }
}
