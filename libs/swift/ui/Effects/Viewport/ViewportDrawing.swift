internal import Concurrency
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportDrawing: Sendable {
    public enum Cap: Sendable {
        case round
        case butt
        case square
    }

    public struct Stroke: Sendable {
        public let width: Float
        public let color: SIMD4<Float>
        public let dash: [Float]
        public let phase: Float
        public let cap: Cap

        public init(width: Float, color: SIMD4<Float>, dash: [Float] = [], phase: Float = 0, cap: Cap = .round) {
            self.width = width
            self.color = color
            self.dash = dash
            self.phase = phase
            self.cap = cap
        }

        fileprivate var uniforms: DraftStrokeRecord {
            let pattern = Array(dash.prefix(8)).map { length in length.isFinite ? max(0, length) : 0 }
            let lengths = pattern + Array(repeating: 0, count: 8 - pattern.count)
            let first = SIMD4(lengths[0], lengths[1], lengths[2], lengths[3])
            let second = SIMD4(lengths[4], lengths[5], lengths[6], lengths[7])
            let (reach, rounding): (Float, Float) =
                switch cap {
                case .round: (1, 1)
                case .butt: (0, 0)
                case .square: (1, 0)
                }
            return DraftStrokeRecord(color: color, first: first, second: second, width: max(0, width), phase: phase, reach: reach, rounding: rounding)
        }
    }

    public struct HiddenStroke: Sendable {
        public let depth: any MTLTexture
        public let stroke: Stroke
        public let depthBias: Float
        public let fade: Float
        public let fadeDepth: Float

        public init(depth: any MTLTexture, stroke: Stroke, depthBias: Float, fade: Float, fadeDepth: Float) {
            self.depth = depth
            self.stroke = stroke
            self.depthBias = depthBias
            self.fade = fade
            self.fadeDepth = fadeDepth
        }
    }

    public struct Pencil: Sendable {
        public let passes: Int
        public let overshoot: Float
        public let wobble: Float
        public let wobbleWavelength: Float
        public let pressure: Float
        public let endPressure: Float
        public let pressureExponent: Float
        public let paperGrain: Float
        public let seed: UInt32

        public init(
            passes: Int, overshoot: Float, wobble: Float, pressure: Float, paperGrain: Float, wobbleWavelength: Float = 1, endPressure: Float = 0.5, pressureExponent: Float = 1, seed: UInt32 = 83
        ) {
            self.passes = min(max(1, passes), 3)
            self.overshoot = overshoot
            self.wobble = wobble
            self.wobbleWavelength = wobbleWavelength
            self.pressure = pressure
            self.endPressure = endPressure
            self.pressureExponent = pressureExponent
            self.paperGrain = paperGrain
            self.seed = seed
        }
    }

    public struct SectionMaterial: Sendable {
        public let color: SIMD4<Float>
        public let ink: SIMD4<Float>
        public let spacing: Float
        public let angle: Float
        public let hatchWidth: Float
        public let cutWidth: Int

        public init(color: SIMD4<Float>, ink: SIMD4<Float>, spacing: Float, angle: Float, hatchWidth: Float, cutWidth: Int) {
            self.color = color
            self.ink = ink
            self.spacing = spacing
            self.angle = angle
            self.hatchWidth = hatchWidth
            self.cutWidth = cutWidth
        }
    }

    private let format: MTLPixelFormat
    private let depthTest: any MTLDepthStencilState
    private let drafting: [any MTLRenderPipelineState]
    private let sectionWinding: any MTLRenderPipelineState
    private let sectionFill: any MTLRenderPipelineState
    private let xrayAccumulate: any MTLRenderPipelineState
    private let xrayResolve: any MTLRenderPipelineState
    private let glassInitialize: any MTLRenderPipelineState
    private let glassAccumulate: any MTLRenderPipelineState
    private let glassResolve: any MTLRenderPipelineState

    public static func prepare(using library: PipelineLibrary, format: MTLPixelFormat) async throws(RenderingError) -> Self {
        let drafting = try await (0..<4).concurrentMap { variant async throws(RenderingError) in
            try await library.renderPipeline(
                vertexFunction: "viewport_draft_vertex", fragmentFunction: "viewport_draft_fragment", colorPixelFormats: [format], blendModes: [.premultipliedAlpha],
                functionConstants: [0: .bool(variant & 1 != 0), 1: .bool(variant & 2 != 0)])
        }
        return try await Self(
            format: format, depthTest: viewportDepthState(on: library.device), drafting: drafting,
            sectionWinding: library.renderPipeline(vertexFunction: "viewport_mesh_vertex", fragmentFunction: "viewport_section_winding", colorPixelFormats: [.r32Float], blendModes: [.additive]),
            sectionFill: library.renderPipeline(vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_section_cap", colorPixelFormats: [format], blendModes: [.premultipliedAlpha]),
            xrayAccumulate: library.renderPipeline(
                vertexFunction: "viewport_xray_vertex", fragmentFunction: "viewport_xray_accumulate", colorPixelFormats: [format, .rgba32Float], blendModes: [.additive, .additive],
                writeMasks: [[], .all]),
            xrayResolve: library.renderPipeline(
                vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_xray_resolve", colorPixelFormats: [format, .rgba32Float], blendModes: [.premultipliedAlpha, .additive],
                writeMasks: [.all, []]),
            glassInitialize: library.renderPipeline(vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_glass_initialize", colorPixelFormats: [format], writeMasks: [[]]),
            glassAccumulate: library.renderPipeline(vertexFunction: "viewport_glass_vertex", fragmentFunction: "viewport_glass_accumulate", colorPixelFormats: [format], writeMasks: [[]]),
            glassResolve: library.renderPipeline(
                vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_glass_resolve", colorPixelFormats: [format], blendModes: [.premultipliedAlpha]))
    }

    public func draftingLines(
        _ segments: ViewportGeometryBuffer<ViewportLineSegment>, camera: ViewportCamera, stroke: Stroke, to target: any MTLTexture, into graph: inout PassGraph, hiddenStyle: HiddenStroke? = nil,
        pencilStyle: Pencil? = nil, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        let scene = hiddenStyle?.depth
        let pipeline = drafting[(scene == nil ? 0 : 1) + (pencilStyle == nil ? 0 : 2)]
        try validateViewportRender(target, inputs: [scene].compactMap(\.self), device: graph.commandQueue.device, pipelineDevice: pipeline.device, buffers: [segments.buffer], format: format)
        let passes = pencilStyle?.passes ?? 1
        let settings = DraftLinesRecord(
            camera: camera.uniforms, visible: stroke.uniforms, hidden: (hiddenStyle?.stroke ?? stroke).uniforms, extent: SIMD2(Float(target.width), Float(target.height)), passes: UInt32(passes),
            overshoot: max(0, pencilStyle?.overshoot ?? 0), wobble: max(0, pencilStyle?.wobble ?? 0), pressure: min(max(0, pencilStyle?.pressure ?? 0), 1),
            grain: min(max(0, pencilStyle?.paperGrain ?? 0), 1), frequency: 1 / max(1e-6, pencilStyle?.wobbleWavelength ?? 1), endPressure: min(max(0, pencilStyle?.endPressure ?? 1), 1),
            pressureExponent: max(1e-4, pencilStyle?.pressureExponent ?? 1), seed: pencilStyle?.seed ?? 0, bias: max(0, hiddenStyle?.depthBias ?? 0), fade: min(max(0, hiddenStyle?.fade ?? 0), 1),
            fadeDepth: max(1e-7, hiddenStyle?.fadeDepth ?? 0))
        let arguments = try renderArguments(settings, into: &graph, geometry: segments.buffer, inputs: [scene])
        try graph.renderPass(descriptor: .color(target, load: load), label: "Viewport.Drafting", usages: arguments.usages) { scope in
            scope.setRenderPipelineState(pipeline)
            scope.setArgumentTable(arguments.table, atStages: [.vertex, .fragment])
            scope.encoder.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: segments.count * passes)
        }
    }

    public func sectionCap(
        closedMesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, plane: ViewportPlane, positions: any MTLTexture, material: SectionMaterial, surfaceBias: Float,
        to target: any MTLTexture, into graph: inout PassGraph, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        try validate(target, inputs: [positions], device: graph.commandQueue.device, geometry: closedMesh)
        let winding = try viewportRenderTexture(target, format: .r32Float)
        let settings = SectionCutRecord(
            camera: camera.uniforms, plane: plane.uniforms, color: material.color, ink: material.ink, extent: SIMD2(Float(target.width), Float(target.height)), bias: max(0, surfaceBias),
            spacing: max(0, material.spacing), angle: material.angle, hatchWidth: max(0, material.hatchWidth), border: UInt32(min(max(0, material.cutWidth), 64)))
        let mesh = try renderArguments(settings, into: &graph, geometry: closedMesh.buffer)
        let fill = try renderArguments(settings, into: &graph, inputs: [winding, positions], uniformStages: .fragment)
        try graph.renderPass(descriptor: .color(winding, load: .clear), label: "Viewport.Section.Winding", usages: mesh.usages) { scope in
            scope.setRenderPipelineState(sectionWinding)
            scope.setArgumentTable(mesh.table, atStages: [.vertex, .fragment])
            scope.encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: closedMesh.count)
        }
        try graph.renderPass(descriptor: .color(target, load: load), label: "Viewport.Section.Fill", usages: fill.usages) { scope in
            scope.setRenderPipelineState(sectionFill)
            scope.setArgumentTable(fill.table, atStages: .fragment)
            scope.encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    public func xray(
        _ mesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, depth: any MTLTexture, density: Float, rimExponent: Float, minimumDensity: Float, depthBias: Float,
        to target: any MTLTexture, into graph: inout PassGraph, focusedObject: UInt32? = nil, otherObjectDensity: Float = 1, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        try validate(target, inputs: [depth], device: graph.commandQueue.device, geometry: mesh)
        let descriptor = try viewportPass(to: target, load: load, behind: depth)
        descriptor.colorAttachments[1].texture = try viewportRenderTexture(target, format: .rgba32Float, storage: .memoryless)
        descriptor.colorAttachments[1].loadAction = .clear
        descriptor.colorAttachments[1].clearColor = MTLClearColorMake(0, 0, 0, 0)
        descriptor.colorAttachments[1].storeAction = .dontCare
        let settings = XrayRecord(
            camera: camera.uniforms, extent: SIMD2(Float(target.width), Float(target.height)), density: max(0, density), rimExponent: max(0.01, rimExponent), facing: min(max(0, minimumDensity), 1),
            others: focusedObject == nil ? 1 : min(max(0, otherObjectDensity), 1), focus: focusedObject ?? .max, bias: max(0, depthBias))
        let geometry = try renderArguments(settings, into: &graph, geometry: mesh.buffer)
        try graph.renderPass(descriptor: descriptor, label: "Viewport.Xray", usages: geometry.usages) { scope in
            scope.setDepthStencilState(depthTest)
            scope.encoder.setDepthClipMode(.clamp)
            scope.setRenderPipelineState(xrayAccumulate)
            scope.setArgumentTable(geometry.table, atStages: [.vertex, .fragment])
            scope.encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: mesh.count)
            scope.setRenderPipelineState(xrayResolve)
            scope.encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    public func layeredTransparency(
        _ mesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, depth: any MTLTexture, tint: SIMD4<Float>, depthBias: Float, to target: any MTLTexture,
        into graph: inout PassGraph, tailDepthFalloff: Float = 4, tailOpacity: Float = 1, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        try validate(target, inputs: [depth], device: graph.commandQueue.device, geometry: mesh)
        let settings = GlassLayersRecord(
            camera: camera.uniforms, tint: tint, depthBias: max(0, depthBias), tailDepthFalloff: min(max(0, tailDepthFalloff), .greatestFiniteMagnitude), tailOpacity: min(max(0, tailOpacity), 1),
            reserved: 0)
        let arguments = try renderArguments(settings, into: &graph, geometry: mesh.buffer)
        let descriptor = try viewportPass(to: target, load: load, behind: depth)
        descriptor.imageblockSampleLength = max(glassInitialize.imageblockSampleLength, glassAccumulate.imageblockSampleLength, glassResolve.imageblockSampleLength)
        try graph.renderPass(descriptor: descriptor, label: "Viewport.Transparency", usages: arguments.usages) { scope in
            scope.setDepthStencilState(depthTest)
            scope.encoder.setDepthClipMode(.clamp)
            scope.setRenderPipelineState(glassInitialize)
            scope.encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            scope.setRenderPipelineState(glassAccumulate)
            scope.setArgumentTable(arguments.table, atStages: [.vertex, .fragment])
            scope.encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: mesh.count)
            scope.setRenderPipelineState(glassResolve)
            scope.setArgumentTable(arguments.table, atStages: .fragment)
            scope.encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    private func validate(_ target: any MTLTexture, inputs: [any MTLTexture], device: any MTLDevice, geometry: ViewportGeometryBuffer<ViewportMeshVertex>) throws(RenderingError) {
        try validateViewportRender(target, inputs: inputs, device: device, pipelineDevice: sectionWinding.device, buffers: [geometry.buffer], format: format)
        try RenderingError.require(geometry.count.isMultiple(of: 3), .parameters)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func validateViewportRender(
    _ target: any MTLTexture, inputs: [any MTLTexture], device: any MTLDevice, pipelineDevice: any MTLDevice, buffers: [any MTLBuffer], format: MTLPixelFormat
) throws(RenderingError) {
    try target.validateWrite(inputs: inputs, device: device, usage: .renderTarget)
    try RenderingError.require(device === pipelineDevice && buffers.allSatisfy { buffer in buffer.device === device }, .sameDevice)
    try RenderingError.require(target.pixelFormat == format, .pixelFormat(target.pixelFormat))
}

func renderReads(_ textures: [any MTLTexture], vertexBuffers: [any MTLBuffer] = []) -> [PassResourceUsage] {
    textures.map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) } + vertexBuffers.map { PassResourceUsage(resource: $0, access: .read(stages: .vertex)) }
}

private func renderArguments(
    _ uniforms: borrowing some BitwiseCopyable, into graph: inout PassGraph, geometry: (any MTLBuffer)? = nil, inputs: [(any MTLTexture)?] = [], uniformStages: MTLStages = [.vertex, .fragment]
) throws(RenderingError) -> (table: any MTL4ArgumentTable, usages: [PassResourceUsage]) {
    let constants = try graph.scratch.allocate(uniforms)
    let vertices = [geometry].compactMap(\.self)
    let buffers: [BufferBinding] = [.buffer(constants.buffer, offset: constants.offset)] + vertices.map { .buffer($0) }
    let table = try graph.argumentTable(buffers: buffers, textures: inputs)
    let usages = renderReads(inputs.compactMap(\.self), vertexBuffers: vertices) + [PassResourceUsage(resource: constants.buffer, access: .read(stages: uniformStages))]
    return (table, usages)
}

func viewportRenderTexture(_ target: any MTLTexture, format: MTLPixelFormat, storage: MTLStorageMode = .private) throws(RenderingError) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: target.width, height: target.height, mipmapped: false)
    descriptor.storageMode = storage
    descriptor.usage = storage == .memoryless ? .renderTarget : [.renderTarget, .shaderRead]
    return try target.device.texture(descriptor)
}
