internal import Algorithms
internal import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [LINES] ---------------------------------------------------------------------------

extension ViewportLineSegment {
    public enum Cap: Sendable {
        case butt
        case round
        case square

        fileprivate var shape: (reach: Float, rounding: Float) {
            switch self {
            case .butt: (0, 0)
            case .round: (1, 1)
            case .square: (1, 0)
            }
        }
    }

    @MemberwiseInit(.public) public struct Stroke: Sendable {
        public let width: Float
        public let color: SIMD4<Float>
        public var dash: [Float] = []
        public var phase: Float = 0
        public var cap: Cap = .round

        fileprivate var uniforms: shader_draft_stroke {
            let count = SIMD8<Float>.scalarCount
            let pattern = SIMD8<Float>(chain(dash, repeatElement(Float.zero, count: count)).prefix(count))
            let lengths = SIMD8<Float>.zero.replacing(with: pattern, where: (pattern .>= 0) .& (pattern .<= .greatestFiniteMagnitude))
            return shader_draft_stroke(color: color, first: lengths.lowHalf, second: lengths.highHalf, width: max(0, width), phase: phase, reach: cap.shape.reach, rounding: cap.shape.rounding)
        }
    }

    @MemberwiseInit(.public) public struct HiddenStroke: Sendable {
        public let depth: any MTLTexture
        public let stroke: Stroke
        public var depthBias: Float = 0
        public var fade: Float = 0
        public var fadeDepth: Float = 1
    }

    @MemberwiseInit(.public) public struct Pencil: Sendable {
        public var passes: Int = 2
        public var overshoot: Float = 4
        public var wobble: Float = 1.2
        public var wobbleWavelength: Float = 1
        public var pressure: Float = 0.75
        public var endPressure: Float = 0.5
        public var pressureExponent: Float = 1
        public var paperGrain: Float = 0.2
        public var seed: UInt32 = 83

        fileprivate var strokes: Int { min(max(1, passes), 3) }

        fileprivate func draw(into lines: inout shader_draft_lines) {
            (lines.overshoot, lines.wobble) = (max(0, overshoot), max(0, wobble))
            (lines.pressure, lines.grain) = (held(pressure, in: 0...1), held(paperGrain, in: 0...1))
            (lines.frequency, lines.end_pressure) = (1 / max(1e-6, wobbleWavelength), held(endPressure, in: 0...1))
            (lines.pressure_exponent, lines.seed) = (max(1e-4, pressureExponent), seed)
        }
    }
}

extension ViewportGeometryBuffer where Element == ViewportLineSegment {
    public func drafted(
        with stroke: ViewportLineSegment.Stroke, hidden: ViewportLineSegment.HiddenStroke? = nil, pencil: ViewportLineSegment.Pencil? = nil, camera: Camera, into target: any MTLTexture,
        load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        let depth = hidden?.depth
        try target.requireExtent(of: [depth].compactMap(\.self))
        let strokes = pencil?.strokes ?? 1
        var settings = shader_draft_lines()
        (settings.camera, settings.passes) = (try camera.flatView(of: target), UInt32(strokes))
        (settings.visible, settings.hidden) = (stroke.uniforms, (hidden?.stroke ?? stroke).uniforms)
        (settings.end_pressure, settings.pressure_exponent, settings.frequency) = (1, 1, 1)
        (settings.bias, settings.fade) = (max(0, hidden?.depthBias ?? 0), held(hidden?.fade ?? 0, in: 0...1))
        settings.fade_depth = max(1e-7, hidden?.fadeDepth ?? 0)
        pencil?.draw(into: &settings)
        let lines = Pass.RenderCommand.draw(
            .viewport("viewport_draft_vertex", "viewport_draft_fragment", constants: [0: .bool(depth != nil), 1: .bool(pencil != nil)]),
            .primitives(.triangleStrip, vertexCount: 4, instances: count * strokes), vertexBindings: [.buffer(1): .buffer(buffer)], fragmentBindings: depth.map { [.texture(0): .texture($0)] } ?? [:],
            sharedBindings: [.buffer(0): .value(settings)])
        return .render(into: target, load: load, label: "Viewport.Drafting") { lines }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass.RenderShader {
    static func viewport(_ vertex: String, _ fragment: String, constants: FunctionConstants = [:], blends: [PipelineBlendMode] = [.premultipliedAlpha], masks: [MTLColorWriteMask] = []) -> Self {
        .functions(vertex: vertex, fragment: fragment, library: .bundle(EffectLibrary.bundle), constants: constants, blendModes: blends, writeMasks: masks)
    }
}

extension MTL4RenderPassDescriptor {
    static func behind(_ depth: any MTLTexture, into target: any MTLTexture, load: MTLLoadAction) throws(RenderingError) -> sending MTL4RenderPassDescriptor {
        try RenderingError.require(depth.pixelFormat.isDepth, .pixelFormat(depth.pixelFormat))
        let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
        descriptor.depthAttachment.texture = depth
        descriptor.depthAttachment.loadAction = .load
        descriptor.depthAttachment.storeAction = .store
        return descriptor
    }
}
