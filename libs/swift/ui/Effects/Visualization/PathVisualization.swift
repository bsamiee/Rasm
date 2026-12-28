internal import Algorithms
internal import CoreGraphics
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
        vertices = samples.indices.compactMap { index -> SIMD4<Float>? in
            let sample = samples[index]
            let position = sample[keyPath: location]
            let distance = arc[index]
            return index + 1 < samples.count && arc[index + 1] == distance ? nil : SIMD4(position.x, position.y, radius(sample, distance / total), distance)
        }
    }

    public var length: Float { vertices.last?.w ?? 0 }

    fileprivate func vertices(through share: Float) -> [SIMD4<Float>] {
        let end = share * length
        let beyond = vertices.partitioningIndex { vertex in vertex.w >= end }
        switch (share > 0 && length.isFinite, share < 1 && vertices.indices.contains(beyond) && beyond > 0) {
        case (false, _): return []
        case (true, false): return vertices
        case (true, true):
            let (from, to) = (vertices[beyond - 1], vertices[beyond])
            return vertices[..<beyond] + [from + (to - from) * ((end - from.w) / (to.w - from.w))]
        }
    }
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

        fileprivate var drawing: Drawing {
            switch treatment {
            case .reveal(let progress, let color):
                return Drawing(progress: RasterVisualization.unit(progress), lines: [Line(color: color)])
            case .pigment(let medium, let color, let radius, let tilt, let progress):
                return Drawing(progress: RasterVisualization.unit(progress), width: 2 * max(0.001, radius), lines: [Line(color: color, medium: medium, lean: tilt)])
            case .link(let color, let highlight, let spacing, let pulseLength, let speed, let time, let arrow, let reduced, let feather, let apex):
                let repeatLength = spacing.isFinite ? max(spacing, 1) : 1
                let pulse = reduced ? 0 : min(max(pulseLength, 0), repeatLength)
                let travel = Double(speed) * Double(time)
                let passed = travel.isFinite ? Float(travel.truncatingRemainder(dividingBy: Double(repeatLength))) : 0
                let tip = arrow.x.isFinite && arrow.y.isFinite ? simd_max(arrow, .zero) : .zero
                let pointed = VectorStrokeStyle(arrow: tip, arrowLean: apex.isFinite ? min(max(apex, -1), 1) : 0)
                let pulsing = VectorStrokeStyle(
                    startCap: .butt, endCap: .butt, dashes: [pulse, repeatLength - pulse], dashPhase: pulse / 2 - passed, dashFade: feather.isFinite ? max(0, feather) : 1)
                return Drawing(lines: [Line(color: color, style: pointed)] + (pulse > 0 ? [Line(color: highlight, style: pulsing)] : []))
            }
        }
    }

    fileprivate struct Line {
        var color: SIMD4<Float>
        var style: VectorStrokeStyle = .standard
        var medium: vector_medium? = nil
        var lean: SIMD2<Float> = .zero
    }

    fileprivate struct Drawing {
        var progress: Float = 1
        var width: Float = 2
        var lines: [Line]
    }

    public static func draw(
        _ tracks: [Track], into target: any MTLTexture, page: vector_page = vector_page(), heights: (any MTLTexture)? = nil, load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
        let drawn = tracks.compactMap { track -> (drawing: Drawing, vertices: [SIMD4<Float>])? in
            let drawing = track.drawing
            let vertices = track.geometry.vertices(through: drawing.progress)
            return vertices.isEmpty ? nil : (drawing, vertices)
        }
        switch drawn.first {
        case nil: return .render(descriptor: descriptor, label: "Strokes")
        case .some: ()
        }
        let paths = try RasterVisualization.spans(drawn.map(\.vertices)).map { span in vector_ribbon_path(first_joint: span.x, joint_count: span.y - span.x, closed: 0) }
        let joints = drawn.flatMap { track in
            track.vertices.map { vertex in vector_joint(position: packed_float3(x: vertex.x, y: vertex.y, z: 0), width: 2 * vertex.z / track.drawing.width, values: .zero) }
        }
        let lines = drawn.enumerated().flatMap { path, track in track.drawing.lines.map { line in (path: path, width: track.drawing.width, line: line) } }
        let dashes = lines.flatMap(\.line.style.dashes)
        let strokes = zip(lines, lines.map(\.line.style.dashes.count).reductions(0, +)).map { row, first in row.line.style.record(width: row.width, firstDash: first, firstWidth: 0) }
        let paints = lines.map { row in
            var paint = vector_paint()
            paint.tint = row.line.color
            return paint
        }
        let ribbons = lines.enumerated().map { index, row in
            var ribbon = vector_ribbon()
            (ribbon.path, ribbon.stroke, ribbon.paint, ribbon.lean) = (UInt32(row.path), UInt32(index), UInt32(index), row.line.lean)
            ribbon.end = vector_ribbon_end(piece: max(paths[row.path].joint_count, 2) - 2, share: 1, values: .zero)
            (ribbon.beneath, ribbon.beneath_paint) = (UInt32(vector_shape.absentIndex), UInt32(vector_shape.absentIndex))
            return ribbon
        }
        let extent = RasterVisualization.extent(target)
        let view = vector_ribbon_view(
            transform: metal_packed_float4x4(rows: (SIMD4(2 / extent.x, 0, 0, 0), SIMD4(0, -2 / extent.y, 0, 0), .zero, SIMD4(-1, 1, 0, 1))), extent: extent, scale: 1, nearest: 0x1p-20, moving: 0)
        let marks = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: target.width, height: target.height, mipmapped: false)
        (marks.storageMode, marks.usage) = (.memoryless, .renderTarget)
        descriptor.colorAttachments[1].texture = try target.device.texture(marks, label: "StrokeMarks")
        (descriptor.colorAttachments[1].loadAction, descriptor.colorAttachments[1].storeAction) = (.clear, .dontCare)
        func slot(_ slot: vector_ribbon_slot) -> Pass.Binding { .buffer(Int(slot.rawValue)) }
        let shared: [Pass.Binding: Pass.Argument] = [slot(vector_ribbon_slot_strokes): .array(strokes), slot(vector_ribbon_slot_view): .value(view)]
        let shaped: [Pass.Binding: Pass.Argument] = [
            slot(vector_ribbon_slot_paths): .array(paths), slot(vector_ribbon_slot_joints): .buffer(try target.device.buffer(copying: joints.span, label: "StrokeJoints")),
            slot(vector_ribbon_slot_distances): .buffer(try target.device.buffer(copying: drawn.flatMap { track in track.vertices.map(\.w) }.span, label: "StrokeDistances"))
        ]
        let even: [Pass.Binding: Pass.Argument] = [
            slot(vector_ribbon_slot_dashes): .array(dashes.isEmpty ? [0] : dashes), slot(vector_ribbon_slot_paints): .array(paints), slot(vector_ribbon_slot_widths): .array([vector_width()])
        ]
        let laid: [Pass.Binding: Pass.Argument] = [
            slot(vector_ribbon_slot_media): .array(lines.map { row in row.line.medium ?? vector_medium() }), slot(vector_ribbon_slot_page): .value(page), .texture(0): .texture(heights)
        ]
        let commands = lines.indices.chunked { one, other in (lines[one].line.medium == nil) == (lines[other].line.medium == nil) }.map { run in
            let inked = lines[run.lowerBound].line.medium != nil
            let shader = Pass.RenderShader.mesh(
                "vector_ribbon_mesh", object: "vector_ribbon_object", fragment: "vector_ribbon_fragment", library: .bundle(VectorScene.shaders),
                constants: [Int(vector_ribbon_constant_gathers.rawValue): .bool(true), Int(vector_ribbon_constant_inked.rawValue): .bool(inked)], blendModes: [.disabled, .disabled])
            return Pass.RenderCommand.mesh(
                shader, .threadgroups(MTLSize(width: run.count, height: 1, depth: 1)), meshThreads: MTLSize(width: Int(vector_ribbon_group_pieces), height: 1, depth: 1),
                objectThreads: MTLSize(width: 1, height: 1, depth: 1), meshBindings: shaped, fragmentBindings: inked ? even.merging(laid) { _, laid in laid } : even,
                sharedBindings: shared.merging([slot(vector_ribbon_slot_ribbons): .array(Array(ribbons[run]))]) { _, own in own })
        }
        return .render(descriptor: descriptor, label: "Strokes") { commands }
    }
}
