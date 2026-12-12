public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportDrawing: Sendable {
    public struct Stroke: Sendable {
        public enum Cap: UInt32, Sendable {
            case round
            case butt
            case square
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

        fileprivate var uniforms: [SIMD4<Float>] {
            let pattern = Array(dash.prefix(8)).map { length in length.isFinite ? max(0, length) : 0 }
            let lengths = pattern + Array(repeating: 0, count: 8 - pattern.count)
            let first = SIMD4(lengths[0], lengths[1], lengths[2], lengths[3])
            let second = SIMD4(lengths[4], lengths[5], lengths[6], lengths[7])
            return [SIMD4(max(0, width), phase, Float(cap.rawValue), 0), color, first, second]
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
        public let pressure: Float
        public let paperGrain: Float

        public init(passes: Int, overshoot: Float, wobble: Float, pressure: Float, paperGrain: Float) {
            self.passes = min(max(1, passes), 3)
            self.overshoot = overshoot
            self.wobble = wobble
            self.pressure = pressure
            self.paperGrain = paperGrain
        }

        fileprivate var uniforms: SIMD4<Float> { SIMD4(max(0, overshoot), max(0, wobble), min(max(0, pressure), 1), min(max(0, paperGrain), 1)) }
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

    public static func prepare(using library: PipelineLibrary, format: MTLPixelFormat) async throws(DomainError<MetalPipelineReason>) -> Self {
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
            xrayAccumulate: library.renderPipeline(vertexFunction: "viewport_xray_vertex", fragmentFunction: "viewport_xray_accumulate", colorPixelFormats: [.rgba32Float], blendModes: [.additive]),
            xrayResolve: library.renderPipeline(
                vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_xray_resolve", colorPixelFormats: [format], blendModes: [.premultipliedAlpha]),
            glassInitialize: library.renderPipeline(vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_glass_initialize", colorPixelFormats: [format], writeMasks: [[]]),
            glassAccumulate: library.renderPipeline(vertexFunction: "viewport_glass_vertex", fragmentFunction: "viewport_glass_accumulate", colorPixelFormats: [format], writeMasks: [[]]),
            glassResolve: library.renderPipeline(
                vertexFunction: "viewport_fullscreen_vertex", fragmentFunction: "viewport_glass_resolve", colorPixelFormats: [format], blendModes: [.premultipliedAlpha]))
    }

    public func draftingLines(
        _ segments: ViewportGeometryBuffer<ViewportLineSegment>, camera: ViewportCamera, stroke: Stroke, to target: any MTLTexture, into graph: inout PassGraph, hiddenStyle: HiddenStroke? = nil,
        pencilStyle: Pencil? = nil, load: MTLLoadAction = .load
    ) throws(DomainError<MetalPipelineReason>) {
        let scene = hiddenStyle?.occlusion
        try validate(target, inputs: [scene].compactMap(\.self), device: graph.commandQueue.device, geometry: segments.buffer, label: "Viewport.Drafting")
        let pipeline =
            switch (hiddenStyle, pencilStyle) {
            case (nil, nil): drafting
            case (.some, nil): hidden
            case (nil, .some): pencil
            case (.some, .some): pencilHidden
            }
        let passes = pencilStyle?.passes ?? 1
        let settings =
            camera.uniforms + [SIMD4(Float(target.width), Float(target.height), Float(passes), 0)] + stroke.uniforms + (hiddenStyle?.stroke ?? stroke).uniforms + [pencilStyle?.uniforms ?? .zero] + [
                SIMD4(max(0, hiddenStyle?.depthBias ?? 0), min(max(0, hiddenStyle?.fade ?? 0), 1), max(1e-7, hiddenStyle?.fadeDepth ?? 0), 0)
            ]
        let arguments = try renderArguments(settings, into: &graph, geometry: segments.buffer, inputs: [scene])
        let accesses = renderReads([scene].compactMap(\.self), geometry: segments.buffer)
        try graph.renderPass(descriptor: viewportRenderDescriptor(target, load: load), label: "Viewport.Drafting", usages: accesses) { scope in
            scope.setRenderPipelineState(pipeline)
            scope.setArgumentTable(arguments, atStages: [.vertex, .fragment])
            scope.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: segments.count * passes)
        }
    }

    public func sectionCap(
        closedMesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, plane: ViewportPlane, positions: any MTLTexture, material: SectionMaterial, surfaceBias: Float,
        to target: any MTLTexture, into graph: inout PassGraph, load: MTLLoadAction = .load
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(target, inputs: [positions], device: graph.commandQueue.device, geometry: closedMesh.buffer, label: "Viewport.Section")
        try requireTriangles(closedMesh.count, label: "Viewport.Section")
        let winding = try viewportRenderTexture(target, format: .r32Float, label: "Viewport.Section.Winding")
        let bounds = SIMD4(Float(target.width), Float(target.height), max(0, surfaceBias), 0)
        let pattern = SIMD4(max(0, material.spacing), material.angle, max(0, material.hatchWidth), Float(min(max(0, material.cutWidth), 64)))
        let settings = camera.uniforms + plane.uniforms + [bounds, pattern, material.color, material.ink]
        let mesh = try renderArguments(settings, into: &graph, geometry: closedMesh.buffer)
        let fill = try renderArguments(settings, into: &graph, inputs: [winding, positions])
        try graph.renderPass(descriptor: viewportRenderDescriptor(winding, load: .clear), label: "Viewport.Section.Winding", usages: renderReads([], geometry: closedMesh.buffer)) { scope in
            scope.setRenderPipelineState(sectionWinding)
            scope.setArgumentTable(mesh, atStages: [.vertex, .fragment])
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: closedMesh.count)
        }
        try graph.renderPass(descriptor: viewportRenderDescriptor(target, load: load), label: "Viewport.Section.Fill", usages: renderReads([winding, positions])) { scope in
            scope.setRenderPipelineState(sectionFill)
            scope.setArgumentTable(fill, atStages: .fragment)
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    public func xray(
        _ mesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, opaquePositions: any MTLTexture, density: Float, rimExponent: Float, minimumDensity: Float, depthBias: Float,
        to target: any MTLTexture, into graph: inout PassGraph, focusedObject: UInt32? = nil, otherObjectDensity: Float = 1, load: MTLLoadAction = .load
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(target, inputs: [opaquePositions], device: graph.commandQueue.device, geometry: mesh.buffer, label: "Viewport.Xray")
        try requireTriangles(mesh.count, label: "Viewport.Xray")
        let accumulation = try viewportRenderTexture(target, format: .rgba32Float, label: "Viewport.Xray.Accumulation")
        let style = SIMD4(max(0, density), max(0.01, rimExponent), min(max(0, minimumDensity), 1), focusedObject == nil ? 1 : min(max(0, otherObjectDensity), 1))
        let selection = SIMD4(Float(bitPattern: focusedObject ?? .max), max(0, depthBias), 0, 0)
        let geometry = try renderArguments(camera.uniforms + [style, selection], into: &graph, geometry: mesh.buffer, inputs: [opaquePositions])
        let fill = try graph.argumentTable(textures: [accumulation])
        try graph.renderPass(descriptor: viewportRenderDescriptor(accumulation, load: .clear), label: "Viewport.Xray.Accumulation", usages: renderReads([opaquePositions], geometry: mesh.buffer)) {
            scope in
            scope.setRenderPipelineState(xrayAccumulate)
            scope.setArgumentTable(geometry, atStages: [.vertex, .fragment])
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: mesh.count)
        }
        try graph.renderPass(descriptor: viewportRenderDescriptor(target, load: load), label: "Viewport.Xray.Resolve", usages: renderReads([accumulation])) { scope in
            scope.setRenderPipelineState(xrayResolve)
            scope.setArgumentTable(fill, atStages: .fragment)
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    public func layeredTransparency(
        _ mesh: ViewportGeometryBuffer<ViewportMeshVertex>, camera: ViewportCamera, opaquePositions: any MTLTexture, tint: SIMD4<Float>, depthBias: Float, to target: any MTLTexture,
        into graph: inout PassGraph, load: MTLLoadAction = .load
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(target, inputs: [opaquePositions], device: graph.commandQueue.device, geometry: mesh.buffer, label: "Viewport.Transparency")
        try requireTriangles(mesh.count, label: "Viewport.Transparency")
        let settings = camera.uniforms + [tint, SIMD4(max(0, depthBias), 0, 0, 0)]
        let arguments = try renderArguments(settings, into: &graph, geometry: mesh.buffer, inputs: [opaquePositions])
        let descriptor = viewportRenderDescriptor(target, load: load)
        descriptor.imageblockSampleLength = max(glassInitialize.imageblockSampleLength, glassAccumulate.imageblockSampleLength, glassResolve.imageblockSampleLength)
        try graph.renderPass(descriptor: descriptor, label: "Viewport.Transparency", usages: renderReads([opaquePositions], geometry: mesh.buffer)) { scope in
            scope.setRenderPipelineState(glassInitialize)
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            scope.setRenderPipelineState(glassAccumulate)
            scope.setArgumentTable(arguments, atStages: [.vertex, .fragment])
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: mesh.count)
            scope.setRenderPipelineState(glassResolve)
            scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    private func validate(_ target: any MTLTexture, inputs: [any MTLTexture], device: any MTLDevice, geometry: any MTLBuffer, label: String) throws(DomainError<MetalPipelineReason>) {
        try validateViewportRender(target, inputs: inputs, device: device, pipelineDevice: drafting.device, buffers: [geometry], format: format, label: label)
    }

    private func requireTriangles(_ count: Int, label: String) throws(DomainError<MetalPipelineReason>) {
        switch count.isMultiple(of: 3) {
        case true: ()
        case false: throw .init(subject: label, reason: .invalidPassUsage("Triangle draws require complete groups of three vertices"))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func validateViewportRender(
    _ target: any MTLTexture, inputs: [any MTLTexture], device: any MTLDevice, pipelineDevice: any MTLDevice, buffers: [any MTLBuffer], format: MTLPixelFormat, label: String
) throws(DomainError<MetalPipelineReason>) {
    try ViewportDispatch.validate(target: target, inputs: inputs, label: label, device: device, usage: .renderTarget)
    switch device === pipelineDevice && target.pixelFormat == format && buffers.allSatisfy({ buffer in buffer.device === device })
        && inputs.allSatisfy({ input in input.width == target.width && input.height == target.height })
    {
    case true: ()
    case false: throw .init(subject: label, reason: .invalidPassUsage("Render textures must match the destination extent and the prepared pipeline's format and device"))
    }
}

func renderReads(_ textures: [any MTLTexture], geometry: (any MTLBuffer)? = nil) -> [PassResourceUsage] {
    let geometryUse = geometry.map { PassResourceUsage(resource: $0, access: .read(stages: .vertex)) }
    return textures.map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) } + [geometryUse].compactMap(\.self)
}

func renderArguments(
    _ uniforms: [SIMD4<Float>], into graph: inout PassGraph, geometry: (any MTLBuffer)? = nil, inputs: [(any MTLTexture)?] = []
) throws(DomainError<MetalPipelineReason>) -> any MTL4ArgumentTable {
    let constants = try graph.scratch.allocate(uniforms.span)
    let buffers: [BufferBinding] = [.buffer(constants.buffer, offset: constants.offset)] + (geometry.map { [.buffer($0)] } ?? [])
    return try graph.argumentTable(buffers: buffers, textures: inputs)
}

func viewportRenderDescriptor(_ target: any MTLTexture, load: MTLLoadAction) -> MTL4RenderPassDescriptor {
    let descriptor = MTL4RenderPassDescriptor()
    descriptor.colorAttachments[0].texture = target
    descriptor.colorAttachments[0].loadAction = load
    descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    descriptor.colorAttachments[0].storeAction = .store
    return descriptor
}

func viewportRenderTexture(_ target: any MTLTexture, format: MTLPixelFormat, label: String) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: target.width, height: target.height, mipmapped: false)
    descriptor.storageMode = .private
    descriptor.usage = [.renderTarget, .shaderRead]
    return try viewportResource(target.device.makeTexture(descriptor: descriptor), label: label)
}
