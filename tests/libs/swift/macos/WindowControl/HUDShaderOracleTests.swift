internal import CustomDump
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import OverlayLayout
internal import Rendering
internal import TestSupport
internal import Testing
internal import TestingSupport

@testable internal import WindowControl

// --- [SUITES] --------------------------------------------------------------------------

@Suite(.metal4, .serialized) struct HUDShaderOracleTests {
    @Test func windowProxyDissolveAtProgressOneLeavesZeroGhostTail() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device, bundle: .module)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_window_proxy_vertex", fragmentFunction: "window_control_window_proxy_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])

        let width = 64
        let height = 64
        let sourceTexture = try oracle.makeTexture(width: width, height: height, usage: .shaderRead) { _, _ in SIMD4<UInt8>(255, 128, 64, 255) }
        let uniforms = WindowProxyUniforms(
            viewport: makeOverlayViewport(width: width, height: height), rimColor: SIMD4<Float>(1, 1, 1, 1), shadowColor: SIMD4<Float>(0, 0, 0, 1), burnColor: SIMD4<Float>(1, 0.5, 0, 1),
            shadowFeather: 6, rimWidth: 2, hdrBoost: 0, burnEmberWidth: 1.5, shadowOffset: SIMD2<Float>(0, 2), mode: .dissolve, flags: [])

        let visibleTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let startInstance = WindowProxyInstance(
            bounds: SIMD4<Float>(8, 8, 48, 48), targetBounds: SIMD4<Float>(8, 8, 48, 48), uvBounds: SIMD4<Float>(0, 0, 1, 1), cornerRadii: SIMD4<Float>(4, 4, 4, 4), progress: 0, opacity: 1,
            pixelBlockSize: 4, edgePeekExtent: 12, feather: 0.2, shadowPad: 8, edge: .bottom, flags: WindowProxyFlags(rawValue: 3))
        try await renderOverlay(ring: ring, pipeline: pipeline, target: visibleTarget, uniforms: uniforms, instances: [startInstance], texture: sourceTexture, vertexCount: 4, instanceCount: 1)
        let visibleTexels = MetalOracleHarness.readTexels(from: visibleTarget)
        let centerOffset = (32 * width + 32) * 4
        #expect(visibleTexels[centerOffset] >= 245)
        #expect(visibleTexels[centerOffset + 3] >= 250)

        let modes: [ShaderWindowProxyMode] = [.dissolve, .burn, .wipe, .circle, .edgePeek]
        try await verifyCases(modes[...]) { mode in
            let dissolvedTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            var modeUniforms = uniforms
            modeUniforms.mode = mode
            var endInstance = startInstance
            endInstance.progress = 1
            try await renderOverlay(ring: ring, pipeline: pipeline, target: dissolvedTarget, uniforms: modeUniforms, instances: [endInstance], texture: sourceTexture, vertexCount: 4, instanceCount: 1)
            let dissolvedTexels = MetalOracleHarness.readTexels(from: dissolvedTarget)
            let hasGhost: Bool = dissolvedTexels.contains { channel in channel != 0 }
            #expect(!hasGhost, "Expected zero ghost tail at progress == 1.0 for mode \(mode)")
        }

        let midBurnTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let burnUniforms = WindowProxyUniforms(
            viewport: uniforms.viewport, rimColor: uniforms.rimColor, shadowColor: uniforms.shadowColor, burnColor: SIMD4<Float>(0, 1, 0, 1), shadowFeather: uniforms.shadowFeather,
            rimWidth: uniforms.rimWidth, hdrBoost: uniforms.hdrBoost, burnEmberWidth: uniforms.burnEmberWidth, shadowOffset: uniforms.shadowOffset, mode: .burn, flags: uniforms.flags)
        var midBurnInstance = startInstance
        midBurnInstance.progress = 0.5
        try await renderOverlay(
            ring: ring, pipeline: pipeline, target: midBurnTarget, uniforms: burnUniforms, instances: [midBurnInstance],
            texture: try oracle.makeTexture(width: width, height: height, usage: .shaderRead) { _, _ in SIMD4<UInt8>(0, 0, 0, 255) }, vertexCount: 4, instanceCount: 1)
        let burnTexels = MetalOracleHarness.readTexels(from: midBurnTarget)
        let hasGreenEmber: Bool = stride(from: 0, to: burnTexels.count, by: 4).contains { base in burnTexels[base + 1] > 20 && burnTexels[base + 3] > 20 }
        #expect(hasGreenEmber, "Expected burn ember band to render burnColor with hdrBoost == 0")
    }

    @Test func radialMenuMatchesClockwiseFromNorthSectorHighlightParity() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device, bundle: .module)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_radial_menu_vertex", fragmentFunction: "window_control_radial_menu_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])

        let width = 64
        let height = 64
        let center = SIMD2<Float>(32, 32)
        let segmentCount: UInt32 = 32
        let vertexCount = Int(segmentCount + 1) * 2
        let sectorHalfCos = cos(Float.pi / 8)

        let directions: [(label: String, pointer: SIMD2<Float>, axis: SIMD2<Float>)] = [
            ("North", SIMD2<Float>(32, 14), SIMD2<Float>(0, -1)), ("East", SIMD2<Float>(50, 32), SIMD2<Float>(1, 0)), ("South", SIMD2<Float>(32, 50), SIMD2<Float>(0, 1)),
            ("West", SIMD2<Float>(14, 32), SIMD2<Float>(-1, 0))
        ]

        try await verifyCases(directions[...]) { entry in
            let uniforms = RadialMenuUniforms(
                viewport: makeOverlayViewport(width: width, height: height), primaryColor: SIMD4<Float>(0, 1, 0, 1), secondaryColor: SIMD4<Float>(0, 0, 1, 1), borderColor: SIMD4<Float>(0, 0, 0, 0),
                glowColor: SIMD4<Float>(0, 0, 0, 0), center: center, pointer: entry.pointer, sectorAxis: entry.axis, sectorCosine: sectorHalfCos, commitRadius: 6, time: 0, progress: 1,
                innerRadius: 10, outerRadius: 26, cornerRadius: 26, borderWidth: 0, deadzoneRadius: 6, ringStepWidth: 0, rimIntensity: 0, rippleAmplitude: 0, hdrBoost: 0, entryScale: 0.84,
                ringIndex: 0, maxVisitedRing: 0, segmentCount: segmentCount, flags: RadialMenuFlags(rawValue: 1 << 2), ringOrigin: 10, reserved: (0, 0, 0))

            let target = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            try await renderOverlay(ring: ring, pipeline: pipeline, target: target, uniforms: uniforms, instances: [UInt32](), texture: nil, vertexCount: vertexCount, instanceCount: 1)
            let texels = MetalOracleHarness.readTexels(from: target)
            directions.forEach { sample in
                let idx = (Int(sample.pointer.y) * width + Int(sample.pointer.x)) * 4
                let green = texels[idx + 1]
                let blue = texels[idx + 2]
                let alpha = texels[idx + 3]
                #expect(alpha >= 245)
                switch sample.label {
                case entry.label:
                    #expect(green >= 250)
                    #expect(blue <= 5)
                default:
                    let texelCenter = SIMD2<Float>(Float(Int(sample.pointer.x)) + 0.5, Float(Int(sample.pointer.y)) + 0.5)
                    let offset = texelCenter - center
                    let diagT = min(max(0.5 + 0.5 * Float(0.5).squareRoot() * ((offset.x + offset.y) / 26.0), 0), 1)
                    let expectedGreen = Int((diagT * 255.0).rounded())
                    let expectedBlue = Int(((1.0 - diagT) * 255.0).rounded())
                    let greenDelta = abs(Int(green) - expectedGreen)
                    let blueDelta = abs(Int(blue) - expectedBlue)
                    #expect(greenDelta <= 3)
                    #expect(blueDelta <= 3)
                }
            }
        }
    }

    @Test func focusBorderHollowFrameAndFunctionConstantSpecialization() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device, bundle: .module)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let noGlowA = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(0), 1: .bool(false)]))
        let glowPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(5), 1: .bool(true)]))

        let width = 64
        let height = 64
        let uniforms = FocusBorderUniforms(viewport: makeOverlayViewport(width: width, height: height), time: 0, hdrBoost: 0, railWidth: 0, sheenWidth: 0.2, style: .solid, flags: [])
        let instance = FocusBorderInstance(
            bounds: SIMD4<Float>(12, 12, 40, 40), cornerRadii: SIMD4<Float>(4, 4, 4, 4), primaryColor: SIMD4<Float>(1, 0, 0, 1), secondaryColor: SIMD4<Float>(0, 0, 1, 1),
            glowColor: SIMD4<Float>(0, 1, 0, 1), thickness: 2, glowRadius: 3, progress: 1, animationSpeed: 1, railOffset: 0, railSpan: 0, alignment: .center, flags: [])

        let noGlowTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: noGlowA, target: noGlowTarget, uniforms: uniforms, instances: [instance], texture: nil, vertexCount: 10, instanceCount: 1)
        let noGlowTexels = MetalOracleHarness.readTexels(from: noGlowTarget)
        let centerIdx = (32 * width + 32) * 4
        let outerGlowProbeIdx = (8 * width + 32) * 4
        let topBorderIdx = (12 * width + 32) * 4
        let leftBorderIdx = (32 * width + 12) * 4
        expectNoDifference(noGlowTexels[centerIdx + 3], 0)
        expectNoDifference(noGlowTexels[outerGlowProbeIdx + 3], 0)
        #expect(noGlowTexels[topBorderIdx] >= 245 && noGlowTexels[topBorderIdx + 3] >= 245)
        #expect(noGlowTexels[leftBorderIdx] >= 245 && noGlowTexels[leftBorderIdx + 3] >= 245)

        let glowTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: glowPipeline, target: glowTarget, uniforms: uniforms, instances: [instance], texture: nil, vertexCount: 10, instanceCount: 1)
        let glowTexels = MetalOracleHarness.readTexels(from: glowTarget)
        expectNoDifference(glowTexels[centerIdx + 3], 0)
        #expect(glowTexels[outerGlowProbeIdx + 1] > 0 && glowTexels[outerGlowProbeIdx + 3] > 0)
    }

    @Test func zoneOverlaySpannedZoneFieldAndTilingGuideParity() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device, bundle: .module)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let zoneOverlayPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_zone_quad_vertex", fragmentFunction: "window_control_zone_overlay_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])
        let zoneFieldPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_zone_field_vertex", fragmentFunction: "window_control_zone_field_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])
        let guidePipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_tiling_guide_vertex", fragmentFunction: "window_control_tiling_guide_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])

        let width = 64
        let height = 64
        let baseUniforms = ZonePassUniforms(
            viewport: makeOverlayViewport(width: width, height: height), glowColor: SIMD4<Float>(0, 0, 0, 0), shadowColor: SIMD4<Float>(0, 0, 0, 0), morphK: 12, shadowFeather: 0, hdrBoost: 0,
            glassRimIntensity: 0.25, zoneOffset: 0, zoneCount: 2, appearance: .system, flags: [])

        let quadZones = [
            ZoneInstance(
                bounds: SIMD4<Float>(4, 4, 20, 20), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(1, 0, 0, 1), accentColor: SIMD4<Float>(1, 0, 0, 1),
                borderColor: SIMD4<Float>(1, 0, 0, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: [], shadowOffset: .zero),
            ZoneInstance(
                bounds: SIMD4<Float>(40, 40, 20, 20), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(0, 1, 0, 1), accentColor: SIMD4<Float>(0, 1, 0, 1),
                borderColor: SIMD4<Float>(0, 1, 0, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: [], shadowOffset: .zero)
        ]

        let quadTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: zoneOverlayPipeline, target: quadTarget, uniforms: baseUniforms, instances: quadZones, texture: nil, vertexCount: 4, instanceCount: 2)
        let quadTexels = MetalOracleHarness.readTexels(from: quadTarget)
        #expect(quadTexels[(14 * width + 14) * 4] >= 245)
        #expect(quadTexels[(50 * width + 50) * 4 + 1] >= 245)
        expectNoDifference(quadTexels[(32 * width + 32) * 4 + 3], 0)

        var fieldUniforms = baseUniforms
        fieldUniforms.zoneOffset = 1
        fieldUniforms.zoneCount = 2
        let spannedFlags = ZoneFlags(rawValue: 6)
        let z0 = ZoneInstance(
            bounds: SIMD4<Float>(2, 2, 12, 12), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(1, 1, 1, 1), accentColor: SIMD4<Float>(1, 1, 1, 1),
            borderColor: SIMD4<Float>(1, 1, 1, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: spannedFlags, shadowOffset: .zero)
        let z1 = ZoneInstance(
            bounds: SIMD4<Float>(16, 24, 14, 16), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(0, 0.5, 1, 1), accentColor: SIMD4<Float>(0, 0.5, 1, 1),
            borderColor: SIMD4<Float>(0, 0.5, 1, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: spannedFlags, shadowOffset: .zero)
        let z2 = ZoneInstance(
            bounds: SIMD4<Float>(34, 24, 14, 16), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(0, 0.5, 1, 1), accentColor: SIMD4<Float>(0, 0.5, 1, 1),
            borderColor: SIMD4<Float>(0, 0.5, 1, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: spannedFlags, shadowOffset: .zero)
        let z3 = ZoneInstance(
            bounds: SIMD4<Float>(50, 50, 12, 12), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(1, 1, 1, 1), accentColor: SIMD4<Float>(1, 1, 1, 1),
            borderColor: SIMD4<Float>(1, 1, 1, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: spannedFlags, shadowOffset: .zero)
        let fieldZones: [ZoneInstance] = [z0, z1, z2, z3]

        let fieldTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: zoneFieldPipeline, target: fieldTarget, uniforms: fieldUniforms, instances: fieldZones, texture: nil, vertexCount: 4, instanceCount: 1)
        let fieldTexels = MetalOracleHarness.readTexels(from: fieldTarget)
        expectNoDifference(fieldTexels[(8 * width + 8) * 4 + 3], 0)
        expectNoDifference(fieldTexels[(56 * width + 56) * 4 + 3], 0)
        #expect(fieldTexels[(32 * width + 23) * 4 + 3] >= 245)
        #expect(fieldTexels[(32 * width + 41) * 4 + 3] >= 245)
        #expect(fieldTexels[(32 * width + 32) * 4 + 3] > 0)

        let guide = TilingGuideInstance(
            bounds: SIMD4<Float>(8, 8, 48, 48), primaryColor: SIMD4<Float>(1, 1, 1, 1), secondaryColor: SIMD4<Float>(0, 1, 0, 1), pointer: SIMD2<Float>(48, 32), lineWidth: 2, centerRatio: 0.25,
            cornerRadius: 4, progress: 1, kind: .dropZone, activeSector: 2)
        let guideTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: guidePipeline, target: guideTarget, uniforms: baseUniforms, instances: [guide], texture: nil, vertexCount: 4, instanceCount: 1)
        let guideTexels = MetalOracleHarness.readTexels(from: guideTarget)
        #expect(guideTexels[(32 * width + 48) * 4 + 1] >= 90)
        #expect(guideTexels[(32 * width + 48) * 4 + 3] >= 90)
        expectNoDifference(guideTexels[(32 * width + 16) * 4 + 3], 0)
    }

    @Test func windowProxyGenieFourEdgesAndOffBoundsTargetPreserveQuadrantsAndZeroTail() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device, bundle: .module)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_window_proxy_vertex", fragmentFunction: "window_control_window_proxy_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1)]))

        let width = 64
        let height = 64
        let quadrantTexture = try oracle.makeTexture(width: 64, height: 64, usage: .shaderRead) { x, y -> SIMD4<UInt8> in
            switch (x < 32, y < 32) {
            case (true, true): SIMD4(255, 0, 0, 255)
            case (false, true): SIMD4(0, 255, 0, 255)
            case (true, false): SIMD4(0, 0, 255, 255)
            case (false, false): SIMD4(255, 255, 255, 255)
            }
        }
        let uniforms = WindowProxyUniforms(
            viewport: makeOverlayViewport(width: width, height: height), rimColor: SIMD4<Float>(0, 0, 0, 0), shadowColor: SIMD4<Float>(0, 0, 0, 0), burnColor: SIMD4<Float>(0, 0, 0, 0),
            shadowFeather: 0, rimWidth: 0, hdrBoost: 0, burnEmberWidth: 1.5, shadowOffset: .zero, mode: .genie, flags: [])

        let edgeCases: [(edge: EdgeDirection, targetBounds: SIMD4<Float>, funnelProbe: (x: Int, y: Int), expectedRGB: (UInt8, UInt8, UInt8))] = [
            (.bottom, SIMD4<Float>(28, 54, 8, 8), (30, 58), (0, 0, 255)), (.top, SIMD4<Float>(28, 2, 8, 8), (30, 6), (255, 0, 0)), (.left, SIMD4<Float>(2, 28, 8, 8), (6, 30), (255, 0, 0)),
            (.right, SIMD4<Float>(54, 28, 8, 8), (58, 30), (0, 255, 0))
        ]

        try await verifyCases(edgeCases[...]) { edgeCase in
            let midInstance = WindowProxyInstance(
                bounds: SIMD4<Float>(16, 16, 32, 32), targetBounds: edgeCase.targetBounds, uvBounds: SIMD4<Float>(0, 0, 1, 1), cornerRadii: SIMD4<Float>(2, 2, 2, 2), progress: 0.45, opacity: 1,
                pixelBlockSize: 2, edgePeekExtent: 6, feather: 0.2, shadowPad: 0, edge: edgeCase.edge, flags: [])
            let midTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            try await renderOverlay(ring: ring, pipeline: pipeline, target: midTarget, uniforms: uniforms, instances: [midInstance], texture: quadrantTexture, vertexCount: 4, instanceCount: 1)
            let midTexels = MetalOracleHarness.readTexels(from: midTarget)
            let probeIdx = (edgeCase.funnelProbe.y * width + edgeCase.funnelProbe.x) * 4
            #expect(midTexels[probeIdx + 3] >= 240)
            let expected = [edgeCase.expectedRGB.0, edgeCase.expectedRGB.1, edgeCase.expectedRGB.2]
            let actual = Array(midTexels[probeIdx..<(probeIdx + 3)])
            zip(actual, expected).enumerated().forEach { channel, colors in
                let (got, want) = colors
                #expect(abs(Int(got) - Int(want)) <= 75, "Edge \(edgeCase.edge) channel \(channel)")
            }

            var endInstance = midInstance
            endInstance.progress = 1
            let endTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            try await renderOverlay(ring: ring, pipeline: pipeline, target: endTarget, uniforms: uniforms, instances: [endInstance], texture: quadrantTexture, vertexCount: 4, instanceCount: 1)
            let endTexels = MetalOracleHarness.readTexels(from: endTarget)
            #expect(!endTexels.contains { channel in channel != 0 })
        }
    }

    @Test func sixKViewportAndSmallGlowProduceFiniteOutputsWithoutHalfOverflow() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device, bundle: .module)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let focusPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba16Float], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(5), 1: .bool(true)]))
        let zonePipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_zone_quad_vertex", fragmentFunction: "window_control_zone_overlay_fragment", colorPixelFormats: [.rgba16Float], blendModes: [.premultipliedAlpha])

        let targetWidth = 64
        let targetHeight = 64
        let viewport = makeOverlayViewport(width: 6_016, height: 3_384, pixelScale: 2)

        let focusTarget = try oracle.makeTexture(width: targetWidth, height: targetHeight, pixelFormat: .rgba16Float, usage: [.renderTarget, .shaderRead])
        let focusUniforms = FocusBorderUniforms(viewport: viewport, time: 0, hdrBoost: 0.5, railWidth: 0, sheenWidth: 0.2, style: .glow, flags: [])
        let focusInstance = FocusBorderInstance(
            bounds: SIMD4<Float>(4_000, 2_000, 1_900, 1_300), cornerRadii: SIMD4<Float>(64, 64, 64, 64), primaryColor: SIMD4<Float>(0.2, 0.7, 1.0, 1.0),
            secondaryColor: SIMD4<Float>(0.8, 0.3, 1.0, 1.0), glowColor: SIMD4<Float>(0.3, 0.9, 1.0, 0.8), thickness: 120, glowRadius: 0.02, progress: 1, animationSpeed: 1, railOffset: 0, railSpan: 0,
            alignment: .outside, flags: [])
        try await renderOverlay(ring: ring, pipeline: focusPipeline, target: focusTarget, uniforms: focusUniforms, instances: [focusInstance], texture: nil, vertexCount: 10, instanceCount: 1)
        let focusSample = MetalOracleHarness.readTexels(from: focusTarget, region: MTLRegionMake2D(41, 50, 1, 1), as: Float16.self)
        let focusFar = MetalOracleHarness.readTexels(from: focusTarget, region: MTLRegionMake2D(4, 4, 1, 1), as: Float16.self)
        let focusFinite = focusSample.allSatisfy(\.isFinite) && focusFar.allSatisfy(\.isFinite)
        #expect(focusFinite)
        #expect(focusSample[3] > 0.5)
        expectNoDifference(focusFar[3], 0)

        let zoneTarget = try oracle.makeTexture(width: targetWidth, height: targetHeight, pixelFormat: .rgba16Float, usage: [.renderTarget, .shaderRead])
        let zoneUniforms = ZonePassUniforms(
            viewport: viewport, glowColor: SIMD4<Float>(0.2, 0.8, 1.0, 0.9), shadowColor: SIMD4<Float>(0, 0, 0, 0.5), morphK: 16, shadowFeather: 8, hdrBoost: 0.25, glassRimIntensity: 0.25,
            zoneOffset: 0, zoneCount: 1, appearance: .glass, flags: ZoneFlags(rawValue: 1 << 6))
        let zoneInstance = ZoneInstance(
            bounds: SIMD4<Float>(4_000, 2_000, 1_900, 1_300), cornerRadii: SIMD4<Float>(64, 64, 64, 64), fillColor: SIMD4<Float>(0.1, 0.3, 0.8, 0.7), accentColor: SIMD4<Float>(0.4, 0.8, 1.0, 0.8),
            borderColor: SIMD4<Float>(1, 1, 1, 0.9), borderWidth: 2, glowRadius: 0.02, sensitivityHalo: 6, haloWidth: 1, progress: 1, stateFlags: ZoneFlags(rawValue: (1 << 1) | (1 << 6)),
            shadowOffset: SIMD2<Float>(0, 4))
        try await renderOverlay(ring: ring, pipeline: zonePipeline, target: zoneTarget, uniforms: zoneUniforms, instances: [zoneInstance], texture: nil, vertexCount: 4, instanceCount: 1)
        let zoneCorner = MetalOracleHarness.readTexels(from: zoneTarget, region: MTLRegionMake2D(42, 38, 1, 1), as: Float16.self)
        let zoneInside = MetalOracleHarness.readTexels(from: zoneTarget, region: MTLRegionMake2D(52, 50, 1, 1), as: Float16.self)
        let cornerFinite = zoneCorner.allSatisfy(\.isFinite)
        let insideFinite = zoneInside.allSatisfy(\.isFinite)
        #expect(cornerFinite)
        #expect(insideFinite)
        #expect(zoneInside[3] > 0.5)
    }

    @Test func pipelineLibrarySpecializesOverlayModesAndDeduplicatesEquivalentConstants() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device, bundle: .module)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)

        let rotatingPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1), 1: .bool(false)]))
        let cachedRotating = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1), 1: .bool(false)]))
        let reversedOrderRotating = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([1: .bool(false), 0: .uint32(1)]))
        let defaultNilConstants = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: nil)
        let defaultEmptyConstants = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants())
        let auroraPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(2), 1: .bool(false)]))
        let rotatingGlowPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_focus_border_vertex", fragmentFunction: "window_control_focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1), 1: .bool(true)]))
        #expect(rotatingPipeline === cachedRotating)
        #expect(rotatingPipeline === reversedOrderRotating)
        #expect(defaultNilConstants === defaultEmptyConstants)
        #expect(rotatingPipeline !== auroraPipeline)
        #expect(rotatingPipeline !== rotatingGlowPipeline)

        let dissolveProxy = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_window_proxy_vertex", fragmentFunction: "window_control_window_proxy_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(2)]))
        let burnProxy = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_window_proxy_vertex", fragmentFunction: "window_control_window_proxy_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(3)]))
        #expect(dissolveProxy !== burnProxy)

        let glassZone = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_zone_quad_vertex", fragmentFunction: "window_control_zone_overlay_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1)]))
        let customZone = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_zone_quad_vertex", fragmentFunction: "window_control_zone_overlay_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(2)]))
        #expect(glassZone !== customZone)

        let dropGuide = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_tiling_guide_vertex", fragmentFunction: "window_control_tiling_guide_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([1: .uint32(0)]))
        let splitGuide = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_tiling_guide_vertex", fragmentFunction: "window_control_tiling_guide_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([1: .uint32(1)]))
        #expect(dropGuide !== splitGuide)
    }

    @Test func radialStepRingsHighlightOnlyTheActiveRing() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device, bundle: .module)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let radialPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_control_radial_menu_vertex", fragmentFunction: "window_control_radial_menu_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])
        let radialTarget = try oracle.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let viewport = makeOverlayViewport(width: 64, height: 64)
        let radialUniforms = RadialMenuUniforms(
            viewport: viewport, primaryColor: SIMD4<Float>(0, 0, 1, 1), secondaryColor: SIMD4<Float>(0, 0, 1, 1), borderColor: SIMD4<Float>(0, 0, 0, 0), glowColor: SIMD4<Float>(0, 1, 0, 1),
            center: SIMD2<Float>(32, 32), pointer: SIMD2<Float>(32, 12), sectorAxis: SIMD2<Float>(0, -1), sectorCosine: 0.96, commitRadius: 5, time: 0, progress: 1, innerRadius: 10, outerRadius: 28,
            cornerRadius: 28, borderWidth: 0, deadzoneRadius: 5, ringStepWidth: 8, rimIntensity: 0, rippleAmplitude: 0, hdrBoost: 0, entryScale: 0.84, ringIndex: 1, maxVisitedRing: 2,
            segmentCount: 32, flags: RadialMenuFlags(rawValue: 1 << 2), ringOrigin: 6, reserved: (0, 0, 0))
        try await renderOverlay(ring: ring, pipeline: radialPipeline, target: radialTarget, uniforms: radialUniforms, instances: [UInt32](), texture: nil, vertexCount: 66, instanceCount: 1)
        let radialTexels = MetalOracleHarness.readTexels(from: radialTarget)
        let activeRingIdx = (16 * 64 + 32) * 4
        let inactiveRingIdx = (19 * 64 + 32) * 4
        #expect(radialTexels[activeRingIdx + 1] > radialTexels[inactiveRingIdx + 1])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func verifyCases<Scenario>(_ scenarios: ArraySlice<Scenario>, perform: (Scenario) async throws -> Void) async throws {
    switch scenarios.first {
    case let scenario?:
        try await perform(scenario)
        try await verifyCases(scenarios.dropFirst(), perform: perform)
    case nil: ()
    }
}

private func makeOverlayViewport(width: Int, height: Int, pixelScale: Float = 1) -> OverlayViewport {
    OverlayViewport(invSize: SIMD2<Float>(1 / Float(width), 1 / Float(height)), pixelScale: pixelScale, invPixelScale: 1 / pixelScale)
}

private func renderOverlay<Uniforms: BitwiseCopyable, Instance: BitwiseCopyable>(
    ring: FrameRing, pipeline: any MTLRenderPipelineState, target: any MTLTexture, uniforms: Uniforms, instances: [Instance], texture: (any MTLTexture)?, vertexCount: Int, instanceCount: Int
) async throws(RenderingError) {
    let descriptor = MTL4RenderPassDescriptor()
    descriptor.colorAttachments[0].texture = target
    descriptor.colorAttachments[0].loadAction = .clear
    descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    descriptor.colorAttachments[0].storeAction = .store

    let submission = try await ring.submit(label: "OverlayOracleRender") { graph throws(RenderingError) in
        let uniformSlice = try graph.scratch.allocate(uniforms)
        let instanceSlice = try graph.scratch.allocate(instances.span)
        graph.residency.retain(target)
        let table = try graph.argumentTable(buffers: [.address(uniformSlice.gpuAddress), .address(instanceSlice.gpuAddress)], textures: [texture])
        try graph.renderPass(descriptor: descriptor, label: "OverlayPass") { pass in
            pass.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(target.width), height: Double(target.height), znear: 0, zfar: 1))
            pass.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
            pass.setRenderPipelineState(pipeline)
            pass.setArgumentTable(table, atStages: [.vertex, .fragment])
            pass.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: vertexCount, instanceCount: instanceCount)
        }
    }
    let metrics = try await ring.awaitCompletion(submission)
    switch metrics.error {
    case let gpuError?: throw .init(.submissionFailed(submission.id, gpuError))
    case nil: ()
    }
}
