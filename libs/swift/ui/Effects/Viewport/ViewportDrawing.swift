internal import Algorithms
internal import EffectsLayout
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
        with stroke: ViewportLineSegment.Stroke, hidden: ViewportLineSegment.HiddenStroke? = nil, pencil: ViewportLineSegment.Pencil? = nil, camera: ViewportCamera, into target: any MTLTexture,
        load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        let depth = hidden?.depth
        try target.requireExtent(of: [depth].compactMap(\.self))
        let strokes = pencil?.strokes ?? 1
        var settings = shader_draft_lines()
        (settings.camera, settings.passes) = (try camera.view(of: target), UInt32(strokes))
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

// --- [MESHES] --------------------------------------------------------------------------

extension ViewportMeshVertex {
    @MemberwiseInit(.public) public struct SectionMaterial: Sendable {
        public let color: SIMD4<Float>
        public let ink: SIMD4<Float>
        public var spacing: Float = 8
        public var angle: Float = .pi / 4
        public var hatchWidth: Float = 1
        public var cutWidth: Int = 2
    }
}

extension ViewportGeometryBuffer where Element == ViewportMeshVertex {
    public func sectionCap(
        cutBy plane: ViewportPlane, material: ViewportMeshVertex.SectionMaterial, surfaceBias: Float = 0, over positions: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture,
        load: MTLLoadAction = .load, in graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        try validate(over: positions, into: target)
        let winding = try graph.texture(.viewportPlane(like: target, format: .r32Float, usage: [.renderTarget, .shaderRead], storage: .private), label: "Viewport.Winding")
        let settings = Pass.Argument.value(
            shader_section_cut(
                camera: try camera.view(of: target), plane: plane.uniforms, color: material.color, ink: material.ink, bias: max(0, surfaceBias), spacing: max(0, material.spacing),
                angle: material.angle, hatch_width: max(0, material.hatchWidth), border: UInt32(min(max(0, material.cutWidth), 64))))
        let crossings = Pass.RenderCommand.draw(
            .viewport("viewport_mesh_vertex", "viewport_section_winding", blends: [.additive]), .primitives(.triangle, vertexCount: count), vertexBindings: [.buffer(1): .buffer(buffer)],
            sharedBindings: [.buffer(0): settings])
        let fill = Pass.RenderCommand.draw(
            .viewport("viewport_fullscreen_vertex", "viewport_section_cap"), .primitives(.triangle, vertexCount: 3),
            fragmentBindings: [.buffer(0): settings, .texture(0): .texture(winding), .texture(1): .texture(positions)])
        return [.render(into: winding, label: "Viewport.Section.Winding") { crossings }, .render(into: target, load: load, label: "Viewport.Section.Fill") { fill }]
    }

    public func xray(
        density: Float, rimExponent: Float = 2, minimumDensity: Float = 0, depthBias: Float = 0, focus: (object: UInt32, othersDensity: Float)? = nil, behind depth: any MTLTexture,
        camera: ViewportCamera, into target: any MTLTexture, load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        try validate(over: depth, into: target)
        let descriptor = try MTL4RenderPassDescriptor.behind(depth, into: target, load: load)
        descriptor.colorAttachments[1].texture = try target.device.texture(.viewportPlane(like: target, format: .rgba32Float, usage: .renderTarget, storage: .memoryless), label: "Viewport.Density")
        descriptor.colorAttachments[1].loadAction = .clear
        descriptor.colorAttachments[1].clearColor = MTLClearColorMake(0, 0, 0, 0)
        descriptor.colorAttachments[1].storeAction = .dontCare
        let settings = shader_xray(
            camera: try camera.view(of: target), density: max(0, density), rim_exponent: max(0.01, rimExponent), facing: held(minimumDensity, in: 0...1),
            others: held(focus?.othersDensity ?? 1, in: 0...1), focus: focus?.object ?? .max, bias: max(0, depthBias))
        let tested = try camera.depthState(on: target.device, clip: .clamp)
        let accumulate = Pass.RenderCommand.draw(
            .viewport("viewport_xray_vertex", "viewport_xray_accumulate", blends: [.additive, .additive], masks: [[], .all]), .primitives(.triangle, vertexCount: count),
            vertexBindings: [.buffer(1): .buffer(buffer)], sharedBindings: [.buffer(0): .value(settings)], state: tested)
        let resolve = Pass.RenderCommand.draw(
            .viewport("viewport_fullscreen_vertex", "viewport_xray_resolve", blends: [.premultipliedAlpha, .additive], masks: [.all, []]), .primitives(.triangle, vertexCount: 3))
        return .render(descriptor: descriptor, label: "Viewport.Xray") {
            accumulate
            resolve
        }
    }

    public func layeredTransparency(
        tint: SIMD4<Float> = .one, depthBias: Float = 0, tailDepthFalloff: Float = 4, tailOpacity: Float = 1, behind depth: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture,
        load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        try validate(over: depth, into: target)
        let descriptor = try MTL4RenderPassDescriptor.behind(depth, into: target, load: load)
        let settings = Pass.Argument.value(
            shader_glass_layers(
                camera: try camera.view(of: target), tint: tint, depth_bias: max(0, depthBias), tail_depth_falloff: held(tailDepthFalloff, in: 0...Float.greatestFiniteMagnitude),
                tail_opacity: held(tailOpacity, in: 0...1), reserved: 0))
        let tested = try camera.depthState(on: target.device, clip: .clamp)
        let fullscreen = Pass.Draw.primitives(.triangle, vertexCount: 3)
        let layers: [Pass.RenderCommand] = [
            .draw(.viewport("viewport_fullscreen_vertex", "viewport_glass_initialize", blends: [.disabled], masks: [[]]), fullscreen),
            .draw(
                .viewport("viewport_glass_vertex", "viewport_glass_accumulate", blends: [.disabled], masks: [[]]), .primitives(.triangle, vertexCount: count),
                vertexBindings: [.buffer(1): .buffer(buffer)], sharedBindings: [.buffer(0): settings], state: tested),
            .draw(.viewport("viewport_fullscreen_vertex", "viewport_glass_resolve"), fullscreen, fragmentBindings: [.buffer(0): settings])
        ]
        return .render(descriptor: descriptor, label: "Viewport.Transparency") { layers }
    }

    private func validate(over positions: any MTLTexture, into target: any MTLTexture) throws(RenderingError) {
        try target.requireExtent(of: [positions])
        try RenderingError.require(count.isMultiple(of: 3), .parameters)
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

extension MTLTextureDescriptor {
    fileprivate static func viewportPlane(like target: any MTLTexture, format: MTLPixelFormat, usage: MTLTextureUsage, storage: MTLStorageMode) -> MTLTextureDescriptor {
        let descriptor = texture2DDescriptor(pixelFormat: format, width: target.width, height: target.height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = storage
        return descriptor
    }
}
