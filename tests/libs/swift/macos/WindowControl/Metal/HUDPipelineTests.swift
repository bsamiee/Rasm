internal import Metal
internal import OverlayLayout
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HUDPipelineRegistry.Entry {
    @MainActor func completed() async throws(RenderingError) -> any MTLRenderPipelineState {
        switch self {
        case .compiling(let task): try await task.value.get()
        case .ready(let pipeline): pipeline
        case .rejected(let error), .coolingDown(let error, _, _): throw error
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) @MainActor struct HUDPipelineTests {
    @Test(arguments: [
        HUDShaderPass.radialMenu, .zoneQuad, .zoneField, .tilingGuide, .focusBorder, .windowProxy(mode: .order), .windowProxy(mode: .camera), .windowProxy(mode: .genie), .windowProxy(mode: .edgePeek)
    ]) func compiledBindingsMatchOverlayLayout(pass: HUDShaderPass) async throws {
        let device = try GPU.current.device
        let pipeline = try await HUDPipelineRegistry.shared.entry(for: pass, pixelFormat: .bgra8Unorm, device: device, reflects: true).completed()
        let reflection = try #require(pipeline.reflection)
        let vertex = reflection.vertexBindings
        let fragment = reflection.fragmentBindings
        switch pass {
        case .radialMenu:
            try vertex.expectBuffer(RadialMenuUniforms.self, at: 0)
            try fragment.expectBuffer(RadialMenuUniforms.self, at: 0)
        case .zoneQuad, .zoneField:
            try vertex.expectBuffer(ZonePassUniforms.self, at: 0)
            try vertex.expectBuffer(ZoneInstance.self, at: 1)
            try fragment.expectBuffer(ZonePassUniforms.self, at: 0)
            try fragment.expectBuffer(ZoneInstance.self, at: 1)
        case .tilingGuide:
            let fields: [PartialKeyPath<TilingGuideInstance>] = [
                \.bounds, \.primaryColor, \.secondaryColor, \.pointer, \.lineWidth, \.centerRatio, \.cornerRadius, \.grip, \.progress, \.kind, \.activeSector
            ]
            try vertex.expectBuffer(OverlayFrame.self, at: 0)
            try vertex.expectBuffer(TilingGuideInstance.self, at: 1, fields: fields)
            try fragment.expectBuffer(TilingGuideInstance.self, at: 1, fields: fields)
        case .focusBorder:
            let fields: [PartialKeyPath<FocusBorderUniforms>] = [\.frame, \.look, \.time, \.phase, \.rampCount, \.railWidth]
            try vertex.expectBuffer(FocusBorderUniforms.self, at: 0, fields: fields)
            try fragment.expectBuffer(FocusBorderUniforms.self, at: 0, fields: fields)
            try vertex.expectBuffer(FocusBorderInstance.self, at: 1)
            try fragment.expectBuffer(FocusBorderInstance.self, at: 1)
            try fragment.expectBuffer(SIMD4<Float>.self, at: 2)
        case .windowProxy:
            try vertex.expectBuffer(WindowProxyUniforms.self, at: 0)
            try vertex.expectBuffer(WindowProxyInstance.self, at: 1)
            try fragment.expectBuffer(WindowProxyUniforms.self, at: 0)
            try fragment.expectBuffer(WindowProxyInstance.self, at: 1)
        }
    }

    @Test(arguments: [
        (HUDShaderPass.windowProxy(mode: .order), HUDShaderPass.windowProxy(mode: .camera)), (.windowProxy(mode: .edgePeek), .windowProxy(mode: .edgePeek, textured: false)), (.zoneQuad, .zoneField)
    ]) func cacheDistinguishesShaderVariants(first: HUDShaderPass, second: HUDShaderPass) async throws {
        let device = try GPU.current.device
        let registry = HUDPipelineRegistry.shared
        let compiled = try await registry.entry(for: first, pixelFormat: .bgra8Unorm, device: device).completed()
        let variant = try await registry.entry(for: second, pixelFormat: .bgra8Unorm, device: device).completed()
        let cached = try registry.entry(for: first, pixelFormat: .bgra8Unorm, device: device).pipeline
        #expect(compiled === cached)
        #expect(compiled !== variant)
    }

    @Test func equivalentFunctionConstantsReuseTheSamePipeline() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary(device: device, bundle: HUDPipelineRegistry.bundle)
        let shader = HUDShaderPass.windowProxy(mode: .genie, textured: false)
        func pipeline(_ constants: FunctionConstants) async throws -> any MTLRenderPipelineState {
            try await library.pipeline(
                for: RenderRequest(.vertex(shader.entryPoints.vertex), fragment: shader.entryPoints.fragment, attachments: [.init(.rgba8Unorm, blend: .premultipliedAlpha)], constants: constants))
        }
        let ordered = try await pipeline(shader.functionConstants)
        let reversed = try await pipeline(FunctionConstants([1: .bool(false), 0: .uint32(ShaderWindowProxyMode.genie.rawValue)]))
        let textured = try await pipeline(HUDShaderPass.windowProxy(mode: .genie, textured: true).functionConstants)
        #expect(ordered === reversed)
        #expect(ordered !== textured)
    }
}
