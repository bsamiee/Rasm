internal import Metal
internal import OverlayLayout
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

extension HUDPipelineRegistry.Entry {
    @MainActor func completed() async throws(RenderingError) -> any MTLRenderPipelineState {
        switch self {
        case .compiling(let task): try await task.value.get()
        case .ready(let pipeline): pipeline
        case .rejected(let error), .coolingDown(let error, _, _): throw error
        }
    }
}

// --- [SUITES] --------------------------------------------------------------------------

@Suite(.tags(.metal), .metal4, .serialized) @MainActor struct HUDPipelineTests {
    @Test(arguments: [
        HUDShaderPass.radialMenu, .zoneQuad(appearance: .glass), .zoneField(appearance: .custom), .tilingGuide(kind: .dropZone), .focusBorder(style: .rotatingGradient, glowEnabled: true),
        .windowProxy(mode: .genie)
    ]) func compiledBindingsMatchOverlayLayout(pass: HUDShaderPass) async throws {
        let device = try MetalDevice.current
        let pipeline = try await HUDPipelineRegistry.shared.entry(for: pass, pixelFormat: .bgra8Unorm, device: device, reflection: [.bindingInfo, .bufferTypeInfo]).completed()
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
            let fields: [PartialKeyPath<TilingGuideInstance>] = [\.bounds, \.primaryColor, \.secondaryColor, \.pointer, \.lineWidth, \.centerRatio, \.cornerRadius, \.progress, \.kind, \.activeSector]
            try vertex.expectBuffer(ZonePassUniforms.self, at: 0)
            try vertex.expectBuffer(TilingGuideInstance.self, at: 1, fields: fields)
            try fragment.expectBuffer(TilingGuideInstance.self, at: 1, fields: fields)
        case .focusBorder:
            let fields: [PartialKeyPath<FocusBorderUniforms>] = [\.viewport, \.time, \.hdrBoost, \.railWidth, \.sheenWidth, \.style, \.flags, \.phase, \.rampCount, \.dash, \.glowExtentMultiplier]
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
        (HUDShaderPass.focusBorder(style: .rotatingGradient, glowEnabled: true), HUDShaderPass.focusBorder(style: .rotatingGradient, glowEnabled: false)),
        (.focusBorder(style: .solid, glowEnabled: true), .focusBorder(style: .magneticSnap, glowEnabled: true)), (.windowProxy(mode: .burn), .windowProxy(mode: .dissolve)),
        (.zoneQuad(appearance: .glass), .zoneQuad(appearance: .custom)), (.tilingGuide(kind: .dropZone), .tilingGuide(kind: .dwindleSplit))
    ]) func cacheDistinguishesShaderVariants(first: HUDShaderPass, second: HUDShaderPass) async throws {
        let device = try MetalDevice.current
        let registry = HUDPipelineRegistry.shared
        let compiled = try await registry.entry(for: first, pixelFormat: .bgra8Unorm, device: device).completed()
        let variant = try await registry.entry(for: second, pixelFormat: .bgra8Unorm, device: device).completed()
        let cached = try registry.entry(for: first, pixelFormat: .bgra8Unorm, device: device).pipeline
        #expect(compiled === cached)
        #expect(compiled !== variant)
    }

    @Test func equivalentFunctionConstantsReuseTheSamePipeline() async throws {
        let device = try MetalDevice.current
        let library = try PipelineLibrary(device: device, library: try PipelineLibrary.loadEffectsLibrary(device: device, bundle: .module))
        let shader = HUDShaderPass.focusBorder(style: .rotatingGradient, glowEnabled: false)
        func pipeline(_ constants: FunctionConstants?) async throws -> any MTLRenderPipelineState {
            try await library.renderPipeline(
                vertexFunction: shader.entryPoints.vertex, fragmentFunction: shader.entryPoints.fragment, colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
                functionConstants: constants)
        }
        let ordered = try await pipeline(shader.functionConstants)
        let reversed = try await pipeline(FunctionConstants([1: .bool(false), 0: .uint32(FocusBorderStyle.rotatingGradient.shaderValue.rawValue)]))
        let unspecified = try await pipeline(nil)
        let empty = try await pipeline(FunctionConstants())
        #expect(ordered === reversed)
        #expect(unspecified === empty)
        #expect(ordered !== unspecified)
    }
}
