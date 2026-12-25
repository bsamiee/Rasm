public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [LINES] ---------------------------------------------------------------------------

extension ViewportLineSegment {
    @MemberwiseInit(.public) public struct Stroke: Sendable {
        public let width: Float
        public let color: SIMD4<Float>
        public var dash: [Float] = []
        public var phase: Float = 0
        public var cap: DraftCap = .round

        fileprivate var uniforms: DraftStrokeRecord {
            let pattern = Array(dash.prefix(8)).map { length in length.isFinite ? max(0, length) : 0 }
            let lengths = pattern + Array(repeating: 0, count: 8 - pattern.count)
            let first = SIMD4(lengths[0], lengths[1], lengths[2], lengths[3])
            let second = SIMD4(lengths[4], lengths[5], lengths[6], lengths[7])
            return DraftStrokeRecord(color: color, first: first, second: second, width: max(0, width), phase: phase, cap: cap)
        }
    }

    @MemberwiseInit(.public) public struct HiddenStroke: Sendable {
        public let positions: any MTLTexture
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
        fileprivate var variation: SIMD4<Float> { SIMD4(max(0, overshoot), max(0, wobble), min(max(0, pressure), 1), min(max(0, paperGrain), 1)) }
        fileprivate var graphite: SIMD4<Float> { SIMD4(1 / max(1e-6, wobbleWavelength), min(max(0, endPressure), 1), max(1e-4, pressureExponent), Float(bitPattern: seed)) }
    }
}

extension ViewportGeometryBuffer where Element == ViewportLineSegment {
    public func drafted(
        with stroke: ViewportLineSegment.Stroke, hidden: ViewportLineSegment.HiddenStroke? = nil, pencil: ViewportLineSegment.Pencil? = nil, camera: ViewportCamera, into target: any MTLTexture,
        load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        let positions = hidden?.positions
        try requireMatchingExtent([positions].compactMap(\.self), as: target)
        let strokes = pencil?.strokes ?? 1
        let settings = DraftLinesRecord(
            camera: camera.uniforms, options: SIMD4(Float(target.width), Float(target.height), Float(strokes), 0), visible: stroke.uniforms, hidden: (hidden?.stroke ?? stroke).uniforms,
            pencil: pencil?.variation ?? .zero, graphite: pencil?.graphite ?? .zero,
            visibility: SIMD4(max(0, hidden?.depthBias ?? 0), min(max(0, hidden?.fade ?? 0), 1), max(1e-7, hidden?.fadeDepth ?? 0), 0))
        let lines = Pass.RenderCommand.draw(
            .viewport("viewport_draft_vertex", "viewport_draft_fragment", constants: [0: .bool(positions != nil), 1: .bool(pencil != nil)]),
            .primitives(.triangleStrip, vertexCount: 4, instances: count * strokes), vertexBindings: [.buffer(1): .buffer(buffer)],
            fragmentBindings: positions.map { [.texture(0): .texture($0)] } ?? [:], sharedBindings: [.buffer(0): .value(settings)])
        return .render(descriptor: .color(target, load: load), label: "Viewport.Drafting", [lines])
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
        let bounds = SIMD4(Float(target.width), Float(target.height), max(0, surfaceBias), 0)
        let pattern = SIMD4(max(0, material.spacing), material.angle, max(0, material.hatchWidth), Float(min(max(0, material.cutWidth), 64)))
        let settings = Pass.Argument.value(SectionCutRecord(camera: camera.uniforms, plane: plane.uniforms, bounds: bounds, pattern: pattern, color: material.color, ink: material.ink))
        let crossings = Pass.RenderCommand.draw(
            .viewport("viewport_mesh_vertex", "viewport_section_winding", blends: [.additive]), .primitives(.triangle, vertexCount: count), vertexBindings: [.buffer(1): .buffer(buffer)],
            sharedBindings: [.buffer(0): settings])
        let fill = Pass.RenderCommand.draw(
            .viewport("viewport_fullscreen_vertex", "viewport_section_cap"), .primitives(.triangle, vertexCount: 3),
            fragmentBindings: [.buffer(0): settings, .texture(0): .texture(winding), .texture(1): .texture(positions)])
        return [
            .render(descriptor: .color(winding, load: .clear), label: "Viewport.Section.Winding", [crossings]),
            .render(descriptor: .color(target, load: load), label: "Viewport.Section.Fill", [fill])
        ]
    }

    public func xray(
        density: Float, rimExponent: Float = 2, minimumDensity: Float = 0, depthBias: Float = 0, focus: (object: UInt32, othersDensity: Float)? = nil, over positions: any MTLTexture,
        camera: ViewportCamera, into target: any MTLTexture, load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        try validate(over: positions, into: target)
        let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
        descriptor.colorAttachments[1].texture = try target.device.texture(
            .viewportPlane(like: target, format: .rgba32Float, usage: .renderTarget, storage: .memoryless), label: "Viewport.Density")
        descriptor.colorAttachments[1].loadAction = .clear
        descriptor.colorAttachments[1].storeAction = .dontCare
        let style = SIMD4(max(0, density), max(0.01, rimExponent), min(max(0, minimumDensity), 1), min(max(0, focus?.othersDensity ?? 1), 1))
        let settings = XrayRecord(camera: camera.uniforms, style: style, selection: SIMD4(Float(bitPattern: focus?.object ?? .max), max(0, depthBias), 0, 0))
        let accumulate = Pass.RenderCommand.draw(
            .viewport("viewport_xray_vertex", "viewport_xray_accumulate", blends: [.additive, .additive], masks: [[], .all]), .primitives(.triangle, vertexCount: count),
            vertexBindings: [.buffer(1): .buffer(buffer)], fragmentBindings: [.texture(0): .texture(positions)], sharedBindings: [.buffer(0): .value(settings)])
        let resolve = Pass.RenderCommand.draw(
            .viewport("viewport_fullscreen_vertex", "viewport_xray_resolve", blends: [.premultipliedAlpha, .additive], masks: [.all, []]), .primitives(.triangle, vertexCount: 3))
        return .render(descriptor: descriptor, label: "Viewport.Xray", [accumulate, resolve])
    }

    public func layeredTransparency(
        tint: SIMD4<Float> = .one, depthBias: Float = 0, tailDepthFalloff: Float = 4, tailOpacity: Float = 1, over positions: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture,
        load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        try validate(over: positions, into: target)
        let settings = Pass.Argument.value(
            GlassLayersRecord(
                camera: camera.uniforms, tint: tint, depthBias: max(0, depthBias), tailDepthFalloff: min(max(0, tailDepthFalloff), .greatestFiniteMagnitude),
                tailOpacity: min(max(0, tailOpacity), 1), reserved: 0))
        let fullscreen = Pass.Draw.primitives(.triangle, vertexCount: 3)
        let layers: [Pass.RenderCommand] = [
            .draw(.viewport("viewport_fullscreen_vertex", "viewport_glass_initialize", blends: [.disabled], masks: [[]]), fullscreen),
            .draw(
                .viewport("viewport_glass_vertex", "viewport_glass_accumulate", blends: [.disabled], masks: [[]]), .primitives(.triangle, vertexCount: count),
                vertexBindings: [.buffer(1): .buffer(buffer)], fragmentBindings: [.texture(0): .texture(positions)], sharedBindings: [.buffer(0): settings]),
            .draw(.viewport("viewport_fullscreen_vertex", "viewport_glass_resolve"), fullscreen, fragmentBindings: [.buffer(0): settings])
        ]
        return .render(descriptor: .color(target, load: load), label: "Viewport.Transparency", layers)
    }

    private func validate(over positions: any MTLTexture, into target: any MTLTexture) throws(RenderingError) {
        try requireMatchingExtent([positions], as: target)
        try RenderingError.require(count.isMultiple(of: 3), .parameters)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass.RenderShader {
    static func viewport(
        _ vertex: String, _ fragment: String, constants: FunctionConstants = [:], blends: [PipelineBlendMode] = [.premultipliedAlpha], masks: [MTLColorWriteMask] = []
    ) -> Self { .functions(vertex: vertex, fragment: fragment, library: .bundle(EffectLibrary.bundle), constants: constants, blendModes: blends, writeMasks: masks) }
}

extension MTLTextureDescriptor {
    fileprivate static func viewportPlane(like target: any MTLTexture, format: MTLPixelFormat, usage: MTLTextureUsage, storage: MTLStorageMode) -> MTLTextureDescriptor {
        let descriptor = texture2DDescriptor(pixelFormat: format, width: target.width, height: target.height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = storage
        return descriptor
    }
}
