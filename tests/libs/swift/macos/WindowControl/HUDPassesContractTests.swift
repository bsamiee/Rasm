import CustomDump
import Effects
import Foundation
import Metal
import MetalPipeline
import QuartzCore
internal import ShaderLayout
import TestSupport
import Testing
@testable internal import WindowControl
import WindowLayout

// --- [CONSTANTS] -----------------------------------------------------------------------

private let hasMetal4Device: Bool = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false

// --- [SUITES] --------------------------------------------------------------------------

@Suite(.enabled(if: hasMetal4Device, "Requires Metal 4 GPU"))
struct HUDPassesContractTests {
    @Test
    @MainActor
    func compilesAllOverlayPipelinesAndVerifiesShaderLayoutReflection() async throws {
        let harness = try MetalOracleHarness()
        let passes: [HUDShaderPass] = [
            .radialMenu,
            .zoneQuad(appearance: .glass),
            .zoneField(appearance: .custom),
            .tilingGuide(kind: .dropZone),
            .focusBorder(style: .rotatingGradient, glowEnabled: true),
            .windowProxy(mode: .genie),
        ]

        for pass in passes {
            let pipeline = try await HUDPipelineRegistry.shared.prewarm(
                pass,
                pixelFormat: .bgra8Unorm,
                device: harness.device,
                reflection: [.bindingInfo, .bufferTypeInfo],
            )
            let vertexBindings: [any MTLBinding] = pipeline.reflection?.vertexBindings ?? []
            let fragmentBindings: [any MTLBinding] = pipeline.reflection?.fragmentBindings ?? []

            switch pass {
                case .radialMenu:
                    let uniforms = try requireBufferContract(in: fragmentBindings, index: 0)
                    try MetalOracleHarness.verifyStructLayout(
                        rasm_radial_menu_uniforms.self,
                        against: uniforms,
                        expectedOffsets: [
                            "viewport": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.viewport)),
                            "primary_color": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.primary_color)),
                            "center": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.center)),
                            "time": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.time)),
                            "flags": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.flags)),
                        ],
                    )
                case .zoneQuad, .zoneField:
                    let uniforms = try requireBufferContract(in: fragmentBindings, index: 0)
                    try MetalOracleHarness.verifyStructLayout(
                        rasm_zone_pass_uniforms.self,
                        against: uniforms,
                        expectedOffsets: [
                            "viewport": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.viewport)),
                            "glow_color": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.glow_color)),
                            "shadow_color": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.shadow_color)),
                            "morph_k": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.morph_k)),
                            "appearance": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.appearance)),
                            "flags": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.flags)),
                        ],
                    )
                    let instance = try requireBufferContract(in: fragmentBindings, index: 1, requirePointerElement: true)
                    try MetalOracleHarness.verifyStructLayout(
                        rasm_zone_instance.self,
                        against: instance,
                        expectedOffsets: [
                            "bounds": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.bounds)),
                            "corner_radii": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.corner_radii)),
                            "fill_color": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.fill_color)),
                            "border_width": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.border_width)),
                            "progress": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.progress)),
                            "state_flags": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.state_flags)),
                        ],
                    )
                case .tilingGuide:
                    let uniforms = try requireBufferContract(in: vertexBindings, index: 0)
                    try MetalOracleHarness.verifyStructLayout(
                        rasm_zone_pass_uniforms.self,
                        against: uniforms,
                        expectedOffsets: [
                            "viewport": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.viewport)),
                            "flags": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.flags)),
                        ],
                    )
                    let guide = try requireBufferContract(in: fragmentBindings, index: 1, requirePointerElement: true)
                    try MetalOracleHarness.verifyStructLayout(
                        rasm_tiling_guide_instance.self,
                        against: guide,
                        expectedOffsets: [
                            "bounds": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.bounds)),
                            "primary_color": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.primary_color)),
                            "line_width": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.line_width)),
                            "kind": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.kind)),
                            "active_sector": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.active_sector)),
                        ],
                    )
                case .focusBorder:
                    let uniforms = try requireBufferContract(in: fragmentBindings, index: 0)
                    try MetalOracleHarness.verifyStructLayout(
                        rasm_focus_border_uniforms.self,
                        against: uniforms,
                        expectedOffsets: [
                            "viewport": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.viewport)),
                            "time": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.time)),
                            "hdr_boost": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.hdr_boost)),
                            "style": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.style)),
                            "flags": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.flags)),
                        ],
                    )
                    let instance = try requireBufferContract(in: fragmentBindings, index: 1, requirePointerElement: true)
                    try MetalOracleHarness.verifyStructLayout(
                        rasm_focus_border_instance.self,
                        against: instance,
                        expectedOffsets: [
                            "bounds": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.bounds)),
                            "corner_radii": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.corner_radii)),
                            "primary_color": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.primary_color)),
                            "thickness": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.thickness)),
                            "progress": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.progress)),
                            "alignment": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.alignment)),
                            "flags": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.flags)),
                        ],
                    )
                case .windowProxy:
                    let uniforms = try requireBufferContract(in: fragmentBindings, index: 0)
                    try MetalOracleHarness.verifyStructLayout(
                        rasm_window_proxy_uniforms.self,
                        against: uniforms,
                        expectedOffsets: [
                            "viewport": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.viewport)),
                            "rim_color": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.rim_color)),
                            "shadow_color": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.shadow_color)),
                            "burn_color": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.burn_color)),
                            "shadow_feather": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.shadow_feather)),
                            "shadow_offset": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.shadow_offset)),
                            "mode": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.mode)),
                            "flags": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.flags)),
                        ],
                    )
                    let instance = try requireBufferContract(in: fragmentBindings, index: 1, requirePointerElement: true)
                    try MetalOracleHarness.verifyStructLayout(
                        rasm_window_proxy_instance.self,
                        against: instance,
                        expectedOffsets: [
                            "bounds": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.bounds)),
                            "target_bounds": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.target_bounds)),
                            "uv_bounds": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.uv_bounds)),
                            "corner_radii": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.corner_radii)),
                            "progress": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.progress)),
                            "opacity": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.opacity)),
                            "edge": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.edge)),
                            "flags": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.flags)),
                        ],
                    )
            }
        }
    }

    @Test
    @MainActor
    func cachesPipelinesByPassVariantAndFunctionConstants() async throws {
        let harness = try MetalOracleHarness()
        let first = try await HUDPipelineRegistry.shared.prewarm(
            .focusBorder(style: .rotatingGradient, glowEnabled: true),
            pixelFormat: .bgra8Unorm,
            device: harness.device,
        )
        let cached = HUDPipelineRegistry.shared.cachedPipeline(
            for: .focusBorder(style: .rotatingGradient, glowEnabled: true),
            pixelFormat: .bgra8Unorm,
            device: harness.device,
        )
        let different = try await HUDPipelineRegistry.shared.prewarm(
            .focusBorder(style: .solid, glowEnabled: false),
            pixelFormat: .bgra8Unorm,
            device: harness.device,
        )
        let extendedStyle = try await HUDPipelineRegistry.shared.prewarm(
            .focusBorder(style: .magneticSnap, glowEnabled: true),
            pixelFormat: .bgra8Unorm,
            device: harness.device,
        )

        #expect(first === cached)
        #expect(first !== different)
        #expect(first !== extendedStyle)
    }

    @Test
    @MainActor
    func rendersZeroGhostTailAtProgressOneForDissolveAndGenieOnGPU() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device)
        let width = 64
        let height = 64
        let sourceTexture = try makeSolidTexture(device: harness.device, width: width, height: height, rgba: (255, 255, 255, 255))
        let viewport = HUDOverlayViewport(size: CGSize(width: width, height: height), pixelScale: 1)

        for mode in [WindowProxyMode.dissolve, WindowProxyMode.genie] {
            let pipeline = try await HUDPipelineRegistry.shared.prewarm(
                .windowProxy(mode: mode),
                pixelFormat: .rgba8Unorm,
                device: harness.device,
            )

            let completedTarget = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)
            let completedInput = WindowProxyPassInput(
                viewport: viewport,
                rimColor: SIMD4(1, 1, 1, 0.5),
                shadowColor: SIMD4(0, 0, 0, 0.5),
                burnColor: SIMD4(1, 0.4, 0.1, 1),
                mode: mode,
                instances: [
                    WindowProxyInstanceInput(
                        bounds: CGRect(x: 8, y: 8, width: 48, height: 48),
                        targetBounds: CGRect(x: 24, y: 56, width: 16, height: 8),
                        progress: 1.0,
                        opacity: 1.0,
                    )
                ],
            )
            let slotA = try await ring.acquireSlot()
            let subA = try ring.submit(slotA) { graph throws(MetalPipelineError) in
                try HUDPasses.encodeWindowProxies(
                    completedInput,
                    texture: sourceTexture,
                    pipeline: pipeline,
                    target: completedTarget,
                    into: &graph,
                )
            }
            let metricsA = try await ring.awaitCompletion(subA)
            let succeededA = metricsA.error == nil
            #expect(succeededA)
            let completedPixels = MetalOracleHarness.readRGBA8Texels(from: completedTarget)
            let isZeroTail = completedPixels.allSatisfy { component in component == 0 }
            #expect(isZeroTail, "Mode \(mode) left non-zero ghost tail at progress == 1.0")

            let startTarget = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)
            let startInput = WindowProxyPassInput(
                viewport: viewport,
                rimColor: .zero,
                shadowColor: .zero,
                burnColor: .zero,
                mode: mode,
                instances: [
                    WindowProxyInstanceInput(
                        bounds: CGRect(x: 8, y: 8, width: 48, height: 48),
                        targetBounds: CGRect(x: 24, y: 56, width: 16, height: 8),
                        progress: 0.0,
                        opacity: 1.0,
                    )
                ],
            )
            let slotB = try await ring.acquireSlot()
            let subB = try ring.submit(slotB) { graph throws(MetalPipelineError) in
                try HUDPasses.encodeWindowProxies(
                    startInput,
                    texture: sourceTexture,
                    pipeline: pipeline,
                    target: startTarget,
                    into: &graph,
                )
            }
            let metricsB = try await ring.awaitCompletion(subB)
            let succeededB = metricsB.error == nil
            #expect(succeededB)
            let startPixels = MetalOracleHarness.readRGBA8Texels(from: startTarget)
            let hasVisiblePixels = startPixels.contains { component in component > 0 }
            #expect(hasVisiblePixels, "Mode \(mode) should render visible proxy pixels at progress == 0.0")
        }
    }

    @Test
    @MainActor
    func bezelRadiiCornerMappingMatchesShaderCornerOrderOnGPU() async throws {
        let radii = BezelRadii(topLeading: 2, topTrailing: 6, bottomLeading: 10, bottomTrailing: 18)
        let instance = ZoneInstanceInput(
            bounds: CGRect(x: 0, y: 0, width: 64, height: 64),
            fillColor: SIMD4(1, 0, 0, 1),
            accentColor: SIMD4(1, 1, 1, 1),
            borderColor: .zero,
            cornerRadii: radii,
        )
        expectNoDifference(instance.abi.corner_radii, SIMD4<Float>(2, 6, 10, 18))

        let harness = try MetalOracleHarness()
        let pipeline = try await HUDPipelineRegistry.shared.prewarm(.zoneQuad(appearance: .custom), pixelFormat: .rgba8Unorm, device: harness.device)
        let target = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let ring = try FrameRing(device: harness.device)
        let viewport = HUDOverlayViewport(drawableSize: CGSize(width: 64, height: 64), pointSize: CGSize(width: 64, height: 64))
        let gpuInstance = ZoneInstanceInput(
            bounds: CGRect(x: 0, y: 0, width: 64, height: 64),
            fillColor: SIMD4(1, 0, 0, 1),
            accentColor: SIMD4(1, 0, 0, 1),
            borderColor: .zero,
            cornerRadii: BezelRadii(topLeading: 0, topTrailing: 0, bottomLeading: 28, bottomTrailing: 0),
            borderWidth: 0,
            glowRadius: 0,
            progress: 1,
        )
        let passInput = ZonePassInput(
            viewport: viewport,
            glowColor: .zero,
            shadowColor: .zero,
            instances: [gpuInstance],
            shadowFeather: 0,
            hdrBoost: 0,
            glassRimIntensity: 0,
            appearance: .custom,
        )
        let slot = try await ring.acquireSlot()
        let sub = try ring.submit(slot) { graph throws(MetalPipelineError) in
            try HUDPasses.encodeZoneOverlay(passInput, spannedField: false, pipeline: pipeline, target: target, into: &graph)
        }
        let metrics = try await ring.awaitCompletion(sub)
        let succeeded = metrics.error == nil
        #expect(succeeded)

        let pixels = MetalOracleHarness.readRGBA8Texels(from: target)
        let bottomLeftAlpha = rgba8Alpha(in: pixels, x: 2, y: 61, width: 64)
        let bottomRightAlpha = rgba8Alpha(in: pixels, x: 61, y: 61, width: 64)
        expectNoDifference(bottomLeftAlpha, 0)
        #expect(bottomRightAlpha > 0)
    }

    @Test
    @MainActor
    func zoneOffsetClampsBoundsAndRendersTargetedSliceOnGPU() async throws {
        let first = ZoneInstanceInput(bounds: CGRect(x: 2, y: 8, width: 24, height: 48), fillColor: SIMD4(1, 0, 0, 1), accentColor: SIMD4(1, 0, 0, 1), borderColor: .zero, borderWidth: 0)
        let second = ZoneInstanceInput(bounds: CGRect(x: 38, y: 8, width: 24, height: 48), fillColor: SIMD4(0, 1, 0, 1), accentColor: SIMD4(0, 1, 0, 1), borderColor: .zero, borderWidth: 0)
        let viewport = HUDOverlayViewport(drawableSize: CGSize(width: 64, height: 64), pointSize: CGSize(width: 64, height: 64))

        let sliceInput = ZonePassInput(
            viewport: viewport,
            glowColor: .zero,
            shadowColor: .zero,
            instances: [first, second],
            shadowFeather: 0,
            hdrBoost: 0,
            glassRimIntensity: 0,
            zoneOffset: 1,
            appearance: .custom,
        )
        expectNoDifference(sliceInput.abi.zone_offset, 1)
        expectNoDifference(sliceInput.abi.zone_count, 1)

        let overOffsetInput = ZonePassInput(
            viewport: viewport,
            glowColor: .zero,
            shadowColor: .zero,
            instances: [first, second],
            zoneOffset: 5,
            appearance: .custom,
        )
        expectNoDifference(overOffsetInput.abi.zone_offset, 2)
        expectNoDifference(overOffsetInput.abi.zone_count, 0)

        let harness = try MetalOracleHarness()
        let pipeline = try await HUDPipelineRegistry.shared.prewarm(.zoneField(appearance: .custom), pixelFormat: .rgba8Unorm, device: harness.device)
        let target = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let ring = try FrameRing(device: harness.device)
        let slot = try await ring.acquireSlot()
        let sub = try ring.submit(slot) { graph throws(MetalPipelineError) in
            try HUDPasses.encodeZoneOverlay(sliceInput, spannedField: true, pipeline: pipeline, target: target, into: &graph)
        }
        let metrics = try await ring.awaitCompletion(sub)
        let succeeded = metrics.error == nil
        #expect(succeeded)

        let pixels = MetalOracleHarness.readRGBA8Texels(from: target)
        let leftSampleAlpha = rgba8Alpha(in: pixels, x: 14, y: 32, width: 64)
        let rightSampleAlpha = rgba8Alpha(in: pixels, x: 50, y: 32, width: 64)
        expectNoDifference(leftSampleAlpha, 0)
        #expect(rightSampleAlpha > 0)
    }

    @Test
    @MainActor
    func radialMenuTilingGuideAndYFlippedZonePreviewRenderOnGPU() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device)
        let viewport = HUDOverlayViewport(drawableSize: CGSize(width: 64, height: 64), pointSize: CGSize(width: 64, height: 64))

        let radialPipeline = try await HUDPipelineRegistry.shared.prewarm(.radialMenu, pixelFormat: .rgba8Unorm, device: harness.device)
        let radialTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let radialInput = RadialMenuPassInput(
            viewport: viewport,
            primaryColor: SIMD4(0.2, 0.6, 1, 0.9),
            secondaryColor: SIMD4(0.1, 0.3, 0.7, 0.7),
            borderColor: SIMD4(1, 1, 1, 0.8),
            glowColor: SIMD4(0.3, 0.7, 1, 0.5),
            center: SIMD2(32, 32),
            pointer: SIMD2(32, 10),
            sectorAxis: SIMD2(0, -1),
            sectorArc: SIMD2(0.7, 0.8),
            innerRadius: 12,
            outerRadius: 28,
            cornerRadius: 28,
            borderWidth: 1,
            deadzoneRadius: 6,
            ringStepWidth: 4,
            rimIntensity: 0.4,
            rippleAmplitude: 0.1,
            segmentCount: 4,
            flags: [.hasSelection],
        )
        let radialSlot = try await ring.acquireSlot()
        let radialSub = try ring.submit(radialSlot) { graph throws(MetalPipelineError) in
            try HUDPasses.encodeRadialMenu(radialInput, pipeline: radialPipeline, target: radialTarget, into: &graph)
        }
        let radialMetrics = try await ring.awaitCompletion(radialSub)
        let radialSucceeded = radialMetrics.error == nil
        #expect(radialSucceeded)
        let radialPixels = MetalOracleHarness.readRGBA8Texels(from: radialTarget)
        let radialSampleAlpha = rgba8Alpha(in: radialPixels, x: 32, y: 12, width: 64)
        #expect(radialSampleAlpha > 0)

        let guidePipeline = try await HUDPipelineRegistry.shared.prewarm(.tilingGuide(kind: .dropZone), pixelFormat: .rgba8Unorm, device: harness.device)
        let guideTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let guideInstance = TilingGuideInstanceInput(
            bounds: CGRect(x: 8, y: 8, width: 48, height: 48),
            primaryColor: SIMD4(0.2, 0.8, 0.4, 0.9),
            secondaryColor: SIMD4(1, 1, 1, 0.9),
            pointer: SIMD2(32, 32),
            kind: .dropZone,
        )
        let guideSlot = try await ring.acquireSlot()
        let guideSub = try ring.submit(guideSlot) { graph throws(MetalPipelineError) in
            try HUDPasses.encodeTilingGuides(viewport: viewport, guides: [guideInstance], pipeline: guidePipeline, target: guideTarget, into: &graph)
        }
        let guideMetrics = try await ring.awaitCompletion(guideSub)
        let guideSucceeded = guideMetrics.error == nil
        #expect(guideSucceeded)
        let guidePixels = MetalOracleHarness.readRGBA8Texels(from: guideTarget)
        #expect(guidePixels.contains { component in component > 0 })

        let zonePipeline = try await HUDPipelineRegistry.shared.prewarm(.zoneQuad(appearance: .custom), pixelFormat: .rgba8Unorm, device: harness.device)
        let zoneTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let snapshot = ZonePreviewSnapshot(
            displayID: 1,
            canvasBounds: CGRect(x: 0, y: 0, width: 64, height: 64),
            zoneRects: [CGRect(x: 8, y: 40, width: 48, height: 20)],
            activeIndices: [0],
            spannedIndices: [],
        )
        let previewConfig = ZonePreviewConfiguration(appearance: .custom, borderWidth: 0, glowRadius: 0, shadowFeather: 0, cornerRadii: .zero)
        let zonePassInput = ZonePreviewGeometry.makeZonePassInput(
            snapshot: snapshot,
            interpolatedSingleZoneRect: nil,
            viewport: viewport,
            context: EffectContext(),
            configuration: previewConfig,
            reduceMotion: true,
            progress: 1,
        )
        let zoneSlot = try await ring.acquireSlot()
        let zoneSub = try ring.submit(zoneSlot) { graph throws(MetalPipelineError) in
            try HUDPasses.encodeZoneOverlay(zonePassInput, spannedField: false, pipeline: zonePipeline, target: zoneTarget, into: &graph)
        }
        let zoneMetrics = try await ring.awaitCompletion(zoneSub)
        let zoneSucceeded = zoneMetrics.error == nil
        #expect(zoneSucceeded)
        let zonePixels = MetalOracleHarness.readRGBA8Texels(from: zoneTarget)
        let topBandAlpha = rgba8Alpha(in: zonePixels, x: 32, y: 14, width: 64)
        let bottomBandAlpha = rgba8Alpha(in: zonePixels, x: 32, y: 50, width: 64)
        #expect(topBandAlpha > 0)
        expectNoDifference(bottomBandAlpha, 0)

        let composedTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let lowerGuide = TilingGuideInstanceInput(
            bounds: CGRect(x: 8, y: 40, width: 48, height: 20),
            primaryColor: SIMD4(0.2, 0.9, 0.4, 1),
            secondaryColor: SIMD4(0.2, 0.9, 0.4, 0.8),
            pointer: SIMD2(32, 50),
            kind: .dropZone,
        )
        let composedSlot = try await ring.acquireSlot()
        let composedSub = try ring.submit(composedSlot) { graph throws(MetalPipelineError) in
            try HUDPasses.encodeZoneOverlay(zonePassInput, spannedField: false, pipeline: zonePipeline, target: composedTarget, into: &graph)
            try HUDPasses.encodeTilingGuides(
                viewport: viewport,
                guides: [lowerGuide],
                pipeline: guidePipeline,
                target: composedTarget,
                into: &graph,
                loadAction: .load,
            )
        }
        let composedMetrics = try await ring.awaitCompletion(composedSub)
        let composedSucceeded = composedMetrics.error == nil
        #expect(composedSucceeded)
        let composedPixels = MetalOracleHarness.readRGBA8Texels(from: composedTarget)
        #expect(rgba8Alpha(in: composedPixels, x: 32, y: 14, width: 64) > 0)
        #expect(rgba8Alpha(in: composedPixels, x: 32, y: 50, width: 64) > 0)

        let borderPipeline = try await HUDPipelineRegistry.shared.prewarm(
            .focusBorder(style: .rotatingGradient, glowEnabled: false),
            pixelFormat: .rgba8Unorm,
            device: harness.device,
        )
        let borderTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let borderInput = FocusBorderPassInput(
            viewport: viewport,
            instances: [
                FocusBorderInstanceInput(
                    bounds: CGRect(x: 12, y: 12, width: 40, height: 40),
                    cornerRadii: .uniform(6),
                    primaryColor: SIMD4(0.2, 0.7, 1, 1),
                    secondaryColor: SIMD4(1, 0.4, 0.7, 1),
                    glowColor: SIMD4(0.2, 0.7, 1, 0.6),
                    thickness: 4,
                    alignment: .outside,
                )
            ],
            style: .rotatingGradient,
        )
        let borderSlot = try await ring.acquireSlot()
        let borderSub = try ring.submit(borderSlot) { graph throws(MetalPipelineError) in
            try HUDPasses.encodeFocusBorders(borderInput, pipeline: borderPipeline, target: borderTarget, into: &graph)
        }
        let borderMetrics = try await ring.awaitCompletion(borderSub)
        let borderSucceeded = borderMetrics.error == nil
        #expect(borderSucceeded)
        let borderPixels = MetalOracleHarness.readRGBA8Texels(from: borderTarget)
        #expect(rgba8Alpha(in: borderPixels, x: 32, y: 10, width: 64) > 0)
        expectNoDifference(rgba8Alpha(in: borderPixels, x: 32, y: 32, width: 64), 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func rgba8Alpha(in pixels: [UInt8], x: Int, y: Int, width: Int) -> UInt8 {
    let pixelOffset = (y * width + x) * 4
    return pixels[pixelOffset + 3]
}

private func requireBufferContract(
    in bindings: [any MTLBinding],
    index: Int,
    requirePointerElement: Bool = false,
) throws -> BufferBindingContract {
    guard let bufferBinding = bindings.first(where: { binding in binding.type == .buffer && binding.index == index }) as? any MTLBufferBinding else {
        throw MetalOracleError.reflectionUnavailable("Missing buffer binding at index \(index)")
    }
    let structType: MTLStructType? =
        if requirePointerElement {
            bufferBinding.bufferPointerType?.elementStructType()
        } else {
            bufferBinding.bufferStructType ?? bufferBinding.bufferPointerType?.elementStructType()
        }
    if requirePointerElement, structType == nil {
        throw MetalOracleError.reflectionUnavailable("Missing pointer element struct at index \(index)")
    }
    let dataSize = bufferBinding.bufferPointerType?.dataSize ?? bufferBinding.bufferDataSize
    let offsets =
        structType.map { reflected in
            Dictionary(uniqueKeysWithValues: reflected.members.map { member in (member.name, member.offset) })
        } ?? [:]
    return BufferBindingContract(name: bufferBinding.name, index: bufferBinding.index, dataSize: dataSize, memberOffsets: offsets)
}

private func makeSolidTexture(
    device: any MTLDevice,
    width: Int,
    height: Int,
    rgba: (UInt8, UInt8, UInt8, UInt8),
) throws -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm,
        width: width,
        height: height,
        mipmapped: false,
    )
    descriptor.storageMode = .shared
    descriptor.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: descriptor) else {
        throw MetalOracleError.resourceCreationFailed("MTLTexture")
    }
    let texel = [rgba.0, rgba.1, rgba.2, rgba.3]
    let bytes = Array(repeatElement(texel, count: width * height).joined())
    bytes.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
            unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: width * 4)
        }
    }
    return texture
}
