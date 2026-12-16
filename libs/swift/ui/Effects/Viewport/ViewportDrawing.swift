internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportDrawing: Sendable {
    public struct Stroke: Sendable {
        public enum Cap: Sendable {
            case round
            case butt
            case square

            fileprivate var tag: DraftCap {
                switch self {
                case .round: .round
                case .butt: .butt
                case .square: .square
                }
            }
        }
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
            return DraftStrokeRecord(color: color, first: first, second: second, width: max(0, width), phase: phase, cap: cap.tag)
        }
    }

    public struct HiddenStroke: Sendable {
        public let occlusion: any MTLTexture
        public let stroke: Stroke
        public let depthBias: Float
        public let fade: Float
        public let fadeDepth: Float

        public init(occlusion: any MTLTexture, stroke: Stroke, depthBias: Float, fade: Float, fadeDepth: Float) {
            self.occlusion = occlusion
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
    private let drafting: any MTLRenderPipelineState
    private let hidden: any MTLRenderPipelineState
    private let pencil: any MTLRenderPipelineState
    private let pencilHidden: any MTLRenderPipelineState
    private let sectionWinding: any MTLRenderPipelineState
    private let sectionFill: any MTLRenderPipelineState
    private let xrayAccumulate: any MTLRenderPipelineState
    private let xrayResolve: any MTLRenderPipelineState
    private let glassInitialize: any MTLRenderPipelineState
    private let glassAccumulate: any MTLRenderPipelineState
    private let glassResolve: any MTLRenderPipelineState

    public static func prepare(using library: PipelineLibrary, format: MTLPixelFormat) async throws(RenderingError) -> Self {
        let glass = transparencyFormat(for: format)
        let drafting = try await library.renderPipeline(
            vertexFunction: "viewport_draft_vertex", fragmentFunction: "viewport_draft_fragment", colorPixelFormats: [format], blendModes: [.premultipliedAlpha],
            functionConstants: [0: .bool(false), 1: .bool(false)])
        let hidden = try await library.renderPipeline(
            vertexFunction: "viewport_draft_vertex", fragmentFunction: "viewport_draft_fragment", colorPixelFormats: [format], blendModes: [.premultipliedAlpha],
            functionConstants: [0: .bool(true), 1: .bool(false)])
        let pencil = try await library.renderPipeline(
            vertexFunction: "viewport_draft_vertex", fragmentFunction: "viewport_draft_fragment", colorPixelFormats: [format], blendModes: [.premultipliedAlpha],
            functionConstants: [0: .bool(false), 1: .bool(true)])
        let pencilHidden = try await library.renderPipeline(
            vertexFunction: "viewport_draft_vertex", fragmentFunction: "viewport_draft_fragment", colorPixelFormats: [format], blendModes: [.premultipliedAlpha],
            functionConstants: [0: .bool(true), 1: .bool(true)])
        return try await Self(
            format: format, drafting: drafting, hidden: hidden, pencil: pencil, pencilHidden: pencilHidden,
            sectionWinding: library.renderPipeline(vertexFunction: "viewport_mesh_vertex", fragmentFunction: "viewport_section_winding", colorPixelFormats: [.r32Float], blendModes: [.additive]),
            sectionFill: library.renderPipeline(vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_section_cap", colorPixelFormats: [format], blendModes: [.premultipliedAlpha]),
            xrayAccumulate: library.renderPipeline(
                vertexFunction: "viewport_xray_vertex", fragmentFunction: "viewport_xray_accumulate", colorPixelFormats: [format, .rgba32Float], blendModes: [.additive, .additive],
                writeMasks: [[], .all]),
            xrayResolve: library.renderPipeline(
                vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_xray_resolve", colorPixelFormats: [format, .rgba32Float], blendModes: [.premultipliedAlpha, .additive],
                writeMasks: [.all, []]),
            glassInitialize: library.renderPipeline(vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_glass_initialize", colorPixelFormats: [glass], writeMasks: [[]]),
            glassAccumulate: library.renderPipeline(vertexFunction: "viewport_glass_vertex", fragmentFunction: "viewport_glass_accumulate", colorPixelFormats: [glass], writeMasks: [[]]),
            glassResolve: library.renderPipeline(
                vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_glass_resolve", colorPixelFormats: [glass], blendModes: [.premultipliedAlpha]))
    }

    public func draftingLines(
        _ segments: ViewportGeometryBuffer<ViewportLineSegment>, camera: ViewportCamera, stroke: Stroke, to target: any MTLTexture, into graph: inout PassGraph, hiddenStyle: HiddenStroke? = nil,
        pencilStyle: Pencil? = nil, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        let scene = hiddenStyle?.occlusion
        try validateViewportRender(target, inputs: [scene].compactMap(\.self), device: graph.commandQueue.device, pipelineDevice: drafting.device, buffers: [segments.buffer], format: format)
        let pipeline =
            switch (hiddenStyle, pencilStyle) {
            case (nil, nil): drafting
            case (.some, nil): hidden
            case (nil, .some): pencil
            case (.some, .some): pencilHidden
            }
        let passes = pencilStyle?.passes ?? 1
        let graphite = pencilStyle.map { style in SIMD4(1 / max(1e-6, style.wobbleWavelength), min(max(0, style.endPressure), 1), max(1e-4, style.pressureExponent), Float(bitPattern: style.seed)) }
        let strokeVariation = pencilStyle.map { style in SIMD4(max(0, style.overshoot), max(0, style.wobble), min(max(0, style.pressure), 1), min(max(0, style.paperGrain), 1)) }
        let settings = DraftLinesRecord(
            camera: camera.uniforms, options: SIMD4(Float(target.width), Float(target.height), Float(passes), 0), visible: stroke.uniforms, hidden: (hiddenStyle?.stroke ?? stroke).uniforms,
            pencil: strokeVariation ?? .zero, graphite: graphite ?? .zero,
            visibility: SIMD4(max(0, hiddenStyle?.depthBias ?? 0), min(max(0, hiddenStyle?.fade ?? 0), 1), max(1e-7, hiddenStyle?.fadeDepth ?? 0), 0))
        let arguments = try renderArguments(settings, into: &graph, geometry: segments.buffer, inputs: [scene])
        try graph.renderPass(descriptor: .color(target, load: load), label: "Viewport.Drafting", usages: arguments.usages) { scope in
            scope.setRenderPipelineState(pipeline)
            scope.setArgumentTable(arguments.table, atStages: [.vertex, .fragment])
            scope.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: segments.count * passes)
        }
    }

    public func sectionCap(
        closedMesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, plane: ViewportPlane, positions: any MTLTexture, material: SectionMaterial, surfaceBias: Float,
        to target: any MTLTexture, into graph: inout PassGraph, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        try validate(target, inputs: [positions], device: graph.commandQueue.device, geometry: closedMesh)
        let winding = try viewportRenderTexture(target, format: .r32Float)
        let bounds = SIMD4(Float(target.width), Float(target.height), max(0, surfaceBias), 0)
        let pattern = SIMD4(max(0, material.spacing), material.angle, max(0, material.hatchWidth), Float(min(max(0, material.cutWidth), 64)))
        let settings = SectionCutRecord(camera: camera.uniforms, plane: plane.uniforms, bounds: bounds, pattern: pattern, color: material.color, ink: material.ink)
        let mesh = try renderArguments(settings, into: &graph, geometry: closedMesh.buffer)
        let fill = try renderArguments(settings, into: &graph, inputs: [winding, positions], uniformStages: .fragment)
        try graph.renderPass(descriptor: .color(winding, load: .clear), label: "Viewport.Section.Winding", usages: mesh.usages) { scope in
            scope.setRenderPipelineState(sectionWinding)
            scope.setArgumentTable(mesh.table, atStages: [.vertex, .fragment])
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: closedMesh.count)
        }
        try graph.renderPass(descriptor: .color(target, load: load), label: "Viewport.Section.Fill", usages: fill.usages) { scope in
            scope.setRenderPipelineState(sectionFill)
            scope.setArgumentTable(fill.table, atStages: .fragment)
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    public func xray(
        _ mesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, opaquePositions: any MTLTexture, density: Float, rimExponent: Float, minimumDensity: Float, depthBias: Float,
        to target: any MTLTexture, into graph: inout PassGraph, focusedObject: UInt32? = nil, otherObjectDensity: Float = 1, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        try validate(target, inputs: [opaquePositions], device: graph.commandQueue.device, geometry: mesh)
        let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
        descriptor.colorAttachments[1].texture = try viewportRenderTexture(target, format: .rgba32Float, storage: .memoryless)
        descriptor.colorAttachments[1].loadAction = .clear
        descriptor.colorAttachments[1].clearColor = MTLClearColorMake(0, 0, 0, 0)
        descriptor.colorAttachments[1].storeAction = .dontCare
        let style = SIMD4(max(0, density), max(0.01, rimExponent), min(max(0, minimumDensity), 1), focusedObject == nil ? 1 : min(max(0, otherObjectDensity), 1))
        let selection = SIMD4(Float(bitPattern: focusedObject ?? .max), max(0, depthBias), 0, 0)
        let geometry = try renderArguments(XrayRecord(camera: camera.uniforms, style: style, selection: selection), into: &graph, geometry: mesh.buffer, inputs: [opaquePositions])
        try graph.renderPass(descriptor: descriptor, label: "Viewport.Xray", usages: geometry.usages) { scope in
            scope.setRenderPipelineState(xrayAccumulate)
            scope.setArgumentTable(geometry.table, atStages: [.vertex, .fragment])
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: mesh.count)
            scope.setRenderPipelineState(xrayResolve)
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    public func layeredTransparency(
        _ mesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, opaquePositions: any MTLTexture, tint: SIMD4<Float>, depthBias: Float, to target: any MTLTexture,
        into graph: inout PassGraph, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        try validate(target, inputs: [opaquePositions], device: graph.commandQueue.device, geometry: mesh)
        let settings = GlassLayersRecord(camera: camera.uniforms, tint: tint, bias: SIMD4(max(0, depthBias), 0, 0, 0))
        let arguments = try renderArguments(settings, into: &graph, geometry: mesh.buffer, inputs: [opaquePositions])
        let glass = Self.transparencyFormat(for: format)
        let resolve = glass == format ? nil : try viewportRenderTexture(target, format: glass)
        let descriptor = MTL4RenderPassDescriptor.color(resolve ?? target, load: resolve == nil ? load : .clear)
        descriptor.imageblockSampleLength = max(glassInitialize.imageblockSampleLength, glassAccumulate.imageblockSampleLength, glassResolve.imageblockSampleLength)
        try graph.renderPass(descriptor: descriptor, label: "Viewport.Transparency", usages: arguments.usages) { scope in
            scope.setRenderPipelineState(glassInitialize)
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            scope.setRenderPipelineState(glassAccumulate)
            scope.setArgumentTable(arguments.table, atStages: [.vertex, .fragment])
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: mesh.count)
            scope.setRenderPipelineState(glassResolve)
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
        switch resolve {
        case let source?: try graph.encode(ImagePresentation().pass(source, into: target, load: load))
        case nil: break
        }
    }

    private static func transparencyFormat(for format: MTLPixelFormat) -> MTLPixelFormat { format == .rgba32Float ? .rgba16Float : format }

    private func validate(_ target: any MTLTexture, inputs: [any MTLTexture], device: any MTLDevice, geometry: ViewportGeometryBuffer<ViewportMeshVertex>) throws(RenderingError) {
        try validateViewportRender(target, inputs: inputs, device: device, pipelineDevice: drafting.device, buffers: [geometry.buffer], format: format)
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
