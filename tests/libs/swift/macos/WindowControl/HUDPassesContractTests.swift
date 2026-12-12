import CustomDump
import Effects
import Errors
import Foundation
import Metal
import MetalPipeline
import QuartzCore
internal import ShaderLayout
import Tagged
import TestSupport
import Testing
@testable internal import WindowControl
import WindowLayout
import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let hasMetal4Device: Bool = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false

// --- [SUITES] --------------------------------------------------------------------------

@Suite(.enabled(if: hasMetal4Device, "Requires Metal 4 GPU")) struct HUDPassesContractTests {
    @Test(arguments: [
        HUDShaderPass.radialMenu, .zoneQuad(appearance: .glass), .zoneField(appearance: .custom), .tilingGuide(kind: .dropZone), .focusBorder(style: .rotatingGradient, glowEnabled: true),
        .windowProxy(mode: .genie)
    ]) @MainActor func compilesAllOverlayPipelinesAndVerifiesShaderLayoutReflection(pass: HUDShaderPass) async throws {
        let harness = try MetalOracleHarness()
        let pipeline = try await HUDPipelineRegistry.shared.prewarm(pass, pixelFormat: .bgra8Unorm, device: harness.device, reflection: [.bindingInfo, .bufferTypeInfo]).get()
        let vertexBindings: [any MTLBinding] = pipeline.reflection?.vertexBindings ?? []
        let fragmentBindings: [any MTLBinding] = pipeline.reflection?.fragmentBindings ?? []

        switch pass {
        case .radialMenu:
            let uniforms = try BufferBindingContract(in: fragmentBindings, index: 0)
            try MetalOracleHarness.verifyStructLayout(
                rasm_radial_menu_uniforms.self, against: uniforms,
                expectedOffsets: [
                    "viewport": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.viewport)),
                    "primary_color": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.primary_color)),
                    "center": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.center)), "time": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.time)),
                    "flags": try #require(MemoryLayout<rasm_radial_menu_uniforms>.offset(of: \.flags))
                ])
        case .zoneQuad, .zoneField:
            let uniforms = try BufferBindingContract(in: fragmentBindings, index: 0)
            try MetalOracleHarness.verifyStructLayout(
                rasm_zone_pass_uniforms.self, against: uniforms,
                expectedOffsets: [
                    "viewport": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.viewport)), "glow_color": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.glow_color)),
                    "shadow_color": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.shadow_color)),
                    "morph_k": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.morph_k)), "appearance": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.appearance)),
                    "flags": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.flags))
                ])
            let instance = try BufferBindingContract(in: fragmentBindings, index: 1)
            try MetalOracleHarness.verifyStructLayout(
                rasm_zone_instance.self, against: instance,
                expectedOffsets: [
                    "bounds": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.bounds)), "corner_radii": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.corner_radii)),
                    "fill_color": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.fill_color)), "border_width": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.border_width)),
                    "progress": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.progress)), "state_flags": try #require(MemoryLayout<rasm_zone_instance>.offset(of: \.state_flags))
                ])
        case .tilingGuide:
            let uniforms = try BufferBindingContract(in: vertexBindings, index: 0)
            try MetalOracleHarness.verifyStructLayout(
                rasm_zone_pass_uniforms.self, against: uniforms,
                expectedOffsets: [
                    "viewport": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.viewport)), "flags": try #require(MemoryLayout<rasm_zone_pass_uniforms>.offset(of: \.flags))
                ])
            let guide = try BufferBindingContract(in: fragmentBindings, index: 1)
            try MetalOracleHarness.verifyStructLayout(
                rasm_tiling_guide_instance.self, against: guide,
                expectedOffsets: [
                    "bounds": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.bounds)),
                    "primary_color": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.primary_color)),
                    "line_width": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.line_width)), "kind": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.kind)),
                    "active_sector": try #require(MemoryLayout<rasm_tiling_guide_instance>.offset(of: \.active_sector))
                ])
        case .focusBorder:
            let uniforms = try BufferBindingContract(in: fragmentBindings, index: 0)
            try MetalOracleHarness.verifyStructLayout(
                rasm_focus_border_uniforms.self, against: uniforms,
                expectedOffsets: [
                    "viewport": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.viewport)), "time": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.time)),
                    "hdr_boost": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.hdr_boost)), "style": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.style)),
                    "flags": try #require(MemoryLayout<rasm_focus_border_uniforms>.offset(of: \.flags))
                ])
            let instance = try BufferBindingContract(in: fragmentBindings, index: 1)
            try MetalOracleHarness.verifyStructLayout(
                rasm_focus_border_instance.self, against: instance,
                expectedOffsets: [
                    "bounds": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.bounds)),
                    "corner_radii": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.corner_radii)),
                    "primary_color": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.primary_color)),
                    "thickness": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.thickness)),
                    "progress": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.progress)),
                    "alignment": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.alignment)), "flags": try #require(MemoryLayout<rasm_focus_border_instance>.offset(of: \.flags))
                ])
        case .windowProxy:
            let uniforms = try BufferBindingContract(in: fragmentBindings, index: 0)
            try MetalOracleHarness.verifyStructLayout(
                rasm_window_proxy_uniforms.self, against: uniforms,
                expectedOffsets: [
                    "viewport": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.viewport)),
                    "rim_color": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.rim_color)),
                    "shadow_color": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.shadow_color)),
                    "burn_color": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.burn_color)),
                    "shadow_feather": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.shadow_feather)),
                    "shadow_offset": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.shadow_offset)),
                    "mode": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.mode)), "flags": try #require(MemoryLayout<rasm_window_proxy_uniforms>.offset(of: \.flags))
                ])
            let instance = try BufferBindingContract(in: fragmentBindings, index: 1)
            try MetalOracleHarness.verifyStructLayout(
                rasm_window_proxy_instance.self, against: instance,
                expectedOffsets: [
                    "bounds": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.bounds)),
                    "target_bounds": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.target_bounds)),
                    "uv_bounds": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.uv_bounds)),
                    "corner_radii": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.corner_radii)),
                    "progress": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.progress)), "opacity": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.opacity)),
                    "edge": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.edge)), "flags": try #require(MemoryLayout<rasm_window_proxy_instance>.offset(of: \.flags))
                ])
        }
    }

    @Test @MainActor func cachesPipelinesByPassVariantAndFunctionConstants() async throws {
        let harness = try MetalOracleHarness()
        let first = try await HUDPipelineRegistry.shared.prewarm(.focusBorder(style: .rotatingGradient, glowEnabled: true), pixelFormat: .bgra8Unorm, device: harness.device).get()
        let cached = try HUDPipelineRegistry.shared.pipeline(for: .focusBorder(style: .rotatingGradient, glowEnabled: true), pixelFormat: .bgra8Unorm, device: harness.device)
        let different = try await HUDPipelineRegistry.shared.prewarm(.focusBorder(style: .solid, glowEnabled: false), pixelFormat: .bgra8Unorm, device: harness.device).get()
        let extendedStyle = try await HUDPipelineRegistry.shared.prewarm(.focusBorder(style: .magneticSnap, glowEnabled: true), pixelFormat: .bgra8Unorm, device: harness.device).get()

        #expect(first === cached)
        #expect(first !== different)
        #expect(first !== extendedStyle)
    }

    @Test(arguments: [WindowProxyMode.dissolve, .genie]) @MainActor func rendersZeroGhostTailAtProgressOneForDissolveAndGenieOnGPU(mode: WindowProxyMode) async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device)
        let width = 64
        let height = 64
        let sourceTexture = try harness.makeTexture(width: width, height: height, usage: .shaderRead) { _, _ in SIMD4<UInt8>(255, 255, 255, 255) }
        let viewport = HUDOverlayViewport(size: CGSize(width: width, height: height), pixelScale: 1)

        _ = try await HUDPipelineRegistry.shared.prewarm(.windowProxy(mode: mode), pixelFormat: .rgba8Unorm, device: harness.device).get()

        let completedTarget = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)
        let completedInput = WindowProxyPassInput(
            rimColor: SIMD4(1, 1, 1, 0.5), shadowColor: SIMD4(0, 0, 0, 0.5), burnColor: SIMD4(1, 0.4, 0.1, 1), mode: mode,
            instances: [WindowProxyInstanceInput(bounds: CGRect(x: 8, y: 8, width: 48, height: 48), targetBounds: CGRect(x: 24, y: 56, width: 16, height: 8), progress: 1.0, opacity: 1.0)])
        let slotA = try await ring.acquireSlot()
        let subA = try ring.submit(slotA) { graph throws(DomainError<MetalPipelineReason>) in
            try graph.hudPass([.windowProxies(completedInput, texture: sourceTexture)], viewport: viewport, target: completedTarget)
        }
        let metricsA = try await ring.awaitCompletion(subA)
        let succeededA = metricsA.error == nil
        #expect(succeededA)
        let completedPixels = MetalOracleHarness.readTexels(from: completedTarget)
        let isZeroTail = completedPixels.allSatisfy { component in component == 0 }
        #expect(isZeroTail, "Mode \(mode) left non-zero ghost tail at progress == 1.0")

        let startTarget = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)
        let startInput = WindowProxyPassInput(
            rimColor: .zero, shadowColor: .zero, burnColor: .zero, mode: mode,
            instances: [WindowProxyInstanceInput(bounds: CGRect(x: 8, y: 8, width: 48, height: 48), targetBounds: CGRect(x: 24, y: 56, width: 16, height: 8), progress: 0.0, opacity: 1.0)])
        let slotB = try await ring.acquireSlot()
        let subB = try ring.submit(slotB) { graph throws(DomainError<MetalPipelineReason>) in
            try graph.hudPass([.windowProxies(startInput, texture: sourceTexture)], viewport: viewport, target: startTarget)
        }
        let metricsB = try await ring.awaitCompletion(subB)
        let succeededB = metricsB.error == nil
        #expect(succeededB)
        let startPixels = MetalOracleHarness.readTexels(from: startTarget)
        let hasVisiblePixels = startPixels.contains { component in component > 0 }
        #expect(hasVisiblePixels, "Mode \(mode) should render visible proxy pixels at progress == 0.0")
    }

    @Test @MainActor func bezelRadiiCornerMappingMatchesShaderCornerOrderOnGPU() async throws {
        let radii = BezelRadii(topLeading: 2, topTrailing: 6, bottomLeading: 10, bottomTrailing: 18)
        let instance = ZoneInstanceInput(bounds: CGRect(x: 0, y: 0, width: 64, height: 64), fillColor: SIMD4(1, 0, 0, 1), accentColor: SIMD4(1, 1, 1, 1), borderColor: .zero, cornerRadii: radii)
        expectNoDifference(instance.abi.corner_radii, SIMD4<Float>(2, 6, 10, 18))

        let harness = try MetalOracleHarness()
        _ = try await HUDPipelineRegistry.shared.prewarm(.zoneQuad(appearance: .custom), pixelFormat: .rgba8Unorm, device: harness.device).get()
        let target = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let ring = try FrameRing(device: harness.device)
        let viewport = HUDOverlayViewport(size: CGSize(width: 64, height: 64), pixelScale: 1)
        let gpuInstance = ZoneInstanceInput(
            bounds: CGRect(x: 0, y: 0, width: 64, height: 64), fillColor: SIMD4(1, 0, 0, 1), accentColor: SIMD4(1, 0, 0, 1), borderColor: .zero,
            cornerRadii: BezelRadii(topLeading: 0, topTrailing: 0, bottomLeading: 28, bottomTrailing: 0), borderWidth: 0, glowRadius: 0, progress: 1)
        let passInput = ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: [gpuInstance], shadowFeather: 0, hdrBoost: 0, glassRimIntensity: 0, appearance: .custom)
        let slot = try await ring.acquireSlot()
        let sub = try ring.submit(slot) { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.zoneQuads(passInput)], viewport: viewport, target: target) }
        let metrics = try await ring.awaitCompletion(sub)
        let succeeded = metrics.error == nil
        #expect(succeeded)

        let pixels = MetalOracleHarness.readTexels(from: target)
        let bottomLeftAlpha = rgba8Alpha(in: pixels, x: 2, y: 61, width: 64)
        let bottomRightAlpha = rgba8Alpha(in: pixels, x: 61, y: 61, width: 64)
        expectNoDifference(bottomLeftAlpha, 0)
        #expect(bottomRightAlpha > 0)
    }

    @Test @MainActor func zoneOffsetClampsBoundsAndRendersTargetedSliceOnGPU() async throws {
        let first = ZoneInstanceInput(bounds: CGRect(x: 2, y: 8, width: 24, height: 48), fillColor: SIMD4(1, 0, 0, 1), accentColor: SIMD4(1, 0, 0, 1), borderColor: .zero, borderWidth: 0)
        let second = ZoneInstanceInput(bounds: CGRect(x: 38, y: 8, width: 24, height: 48), fillColor: SIMD4(0, 1, 0, 1), accentColor: SIMD4(0, 1, 0, 1), borderColor: .zero, borderWidth: 0)
        let viewport = HUDOverlayViewport(size: CGSize(width: 64, height: 64), pixelScale: 1)

        let sliceInput = ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: [first, second], shadowFeather: 0, hdrBoost: 0, glassRimIntensity: 0, zoneOffset: 1, appearance: .custom)
        expectNoDifference(sliceInput.abi(in: viewport).zone_offset, 1)
        expectNoDifference(sliceInput.abi(in: viewport).zone_count, 1)

        let overOffsetInput = ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: [first, second], zoneOffset: 5, appearance: .custom)
        expectNoDifference(overOffsetInput.abi(in: viewport).zone_offset, 2)
        expectNoDifference(overOffsetInput.abi(in: viewport).zone_count, 0)

        let harness = try MetalOracleHarness()
        _ = try await HUDPipelineRegistry.shared.prewarm(.zoneField(appearance: .custom), pixelFormat: .rgba8Unorm, device: harness.device).get()
        let target = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let ring = try FrameRing(device: harness.device)
        let slot = try await ring.acquireSlot()
        let sub = try ring.submit(slot) { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.zoneField(sliceInput)], viewport: viewport, target: target) }
        let metrics = try await ring.awaitCompletion(sub)
        let succeeded = metrics.error == nil
        #expect(succeeded)

        let pixels = MetalOracleHarness.readTexels(from: target)
        let leftSampleAlpha = rgba8Alpha(in: pixels, x: 14, y: 32, width: 64)
        let rightSampleAlpha = rgba8Alpha(in: pixels, x: 50, y: 32, width: 64)
        expectNoDifference(leftSampleAlpha, 0)
        #expect(rightSampleAlpha > 0)
    }

    @Test @MainActor func radialMenuTilingGuideAndYFlippedZonePreviewRenderOnGPU() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device)
        let viewport = HUDOverlayViewport(size: CGSize(width: 64, height: 64), pixelScale: 1)

        _ = try await HUDPipelineRegistry.shared.prewarm(.radialMenu, pixelFormat: .rgba8Unorm, device: harness.device).get()
        let radialTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let radialInput = rasm_radial_menu_uniforms(
            viewport: viewport.abi, primary_color: SIMD4(0.2, 0.6, 1, 0.9), secondary_color: SIMD4(0.1, 0.3, 0.7, 0.7), border_color: SIMD4(1, 1, 1, 0.8), glow_color: SIMD4(0.3, 0.7, 1, 0.5),
            center: SIMD2(32, 32), pointer: SIMD2(32, 10), sector_axis: SIMD2(0, -1), sector_arc: SIMD2(0.7, 0.8), time: 0, progress: 1, inner_radius: 12, outer_radius: 28, corner_radius: 28,
            border_width: 1, deadzone_radius: 6, ring_step_width: 4, rim_intensity: 0.4, ripple_amplitude: 0.1, hdr_boost: 0, entry_scale: 0.84, ring_index: 0, max_visited_ring: 0, segment_count: 4,
            flags: [.has_selection])
        let radialSlot = try await ring.acquireSlot()
        let radialSub = try ring.submit(radialSlot) { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.radialMenu(radialInput)], viewport: viewport, target: radialTarget) }
        let radialMetrics = try await ring.awaitCompletion(radialSub)
        let radialSucceeded = radialMetrics.error == nil
        #expect(radialSucceeded)
        let radialPixels = MetalOracleHarness.readTexels(from: radialTarget)
        let radialSampleAlpha = rgba8Alpha(in: radialPixels, x: 32, y: 12, width: 64)
        #expect(radialSampleAlpha > 0)

        _ = try await HUDPipelineRegistry.shared.prewarm(.tilingGuide(kind: .dropZone), pixelFormat: .rgba8Unorm, device: harness.device).get()
        let guideTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let guideInstance = TilingGuideInstanceInput(
            bounds: CGRect(x: 8, y: 8, width: 48, height: 48), primaryColor: SIMD4(0.2, 0.8, 0.4, 0.9), secondaryColor: SIMD4(1, 1, 1, 0.9), pointer: SIMD2(32, 32), kind: .dropZone)
        let guideSlot = try await ring.acquireSlot()
        let guideSub = try ring.submit(guideSlot) { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.tilingGuides([guideInstance])], viewport: viewport, target: guideTarget) }
        let guideMetrics = try await ring.awaitCompletion(guideSub)
        let guideSucceeded = guideMetrics.error == nil
        #expect(guideSucceeded)
        let guidePixels = MetalOracleHarness.readTexels(from: guideTarget)
        #expect(guidePixels.contains { component in component > 0 })

        _ = try await HUDPipelineRegistry.shared.prewarm(.zoneQuad(appearance: .custom), pixelFormat: .rgba8Unorm, device: harness.device).get()
        let zoneTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let zone = ZoneInstanceInput(
            bounds: CGRect(x: 8, y: 40, width: 48, height: 20).flippedTopLeft(in: CGRect(x: 0, y: 0, width: 64, height: 64)), fillColor: SIMD4(1, 0, 0, 1), accentColor: SIMD4(1, 0, 0, 1),
            borderColor: .zero, cornerRadii: .zero, borderWidth: 0, glowRadius: 0)
        let zonePassInput = ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: [zone], shadowFeather: 0, appearance: .custom)
        let zoneSlot = try await ring.acquireSlot()
        let zoneSub = try ring.submit(zoneSlot) { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.zoneQuads(zonePassInput)], viewport: viewport, target: zoneTarget) }
        let zoneMetrics = try await ring.awaitCompletion(zoneSub)
        let zoneSucceeded = zoneMetrics.error == nil
        #expect(zoneSucceeded)
        let zonePixels = MetalOracleHarness.readTexels(from: zoneTarget)
        let topBandAlpha = rgba8Alpha(in: zonePixels, x: 32, y: 14, width: 64)
        let bottomBandAlpha = rgba8Alpha(in: zonePixels, x: 32, y: 50, width: 64)
        #expect(topBandAlpha > 0)
        expectNoDifference(bottomBandAlpha, 0)

        let composedTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let lowerGuide = TilingGuideInstanceInput(
            bounds: CGRect(x: 8, y: 40, width: 48, height: 20), primaryColor: SIMD4(0.2, 0.9, 0.4, 1), secondaryColor: SIMD4(0.2, 0.9, 0.4, 0.8), pointer: SIMD2(32, 50), kind: .dropZone)
        let composedSlot = try await ring.acquireSlot()
        let composedSub = try ring.submit(composedSlot) { graph throws(DomainError<MetalPipelineReason>) in
            try graph.hudPass([.zoneQuads(zonePassInput), .tilingGuides([lowerGuide])], viewport: viewport, target: composedTarget)
        }
        let composedMetrics = try await ring.awaitCompletion(composedSub)
        let composedSucceeded = composedMetrics.error == nil
        #expect(composedSucceeded)
        let composedPixels = MetalOracleHarness.readTexels(from: composedTarget)
        #expect(rgba8Alpha(in: composedPixels, x: 32, y: 14, width: 64) > 0)
        #expect(rgba8Alpha(in: composedPixels, x: 32, y: 50, width: 64) > 0)

        _ = try await HUDPipelineRegistry.shared.prewarm(.focusBorder(style: .rotatingGradient, glowEnabled: false), pixelFormat: .rgba8Unorm, device: harness.device).get()
        let borderTarget = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let borderInput = FocusBorderPassInput(
            instances: [
                rasm_focus_border_instance(
                    bounds: SIMD4(12, 12, 40, 40), corner_radii: SIMD4(repeating: 6), primary_color: SIMD4(0.2, 0.7, 1, 1), secondary_color: SIMD4(1, 0.4, 0.7, 1), glow_color: SIMD4(0.2, 0.7, 1, 0.6),
                    thickness: 4, glow_radius: 0, progress: 1, animation_speed: 1, rail_offset: 0, rail_span: 0, alignment: .outside, flags: [])
            ], style: .rotatingGradient)
        let borderSlot = try await ring.acquireSlot()
        let borderSub = try ring.submit(borderSlot) { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.focusBorders(borderInput)], viewport: viewport, target: borderTarget) }
        let borderMetrics = try await ring.awaitCompletion(borderSub)
        let borderSucceeded = borderMetrics.error == nil
        #expect(borderSucceeded)
        let borderPixels = MetalOracleHarness.readTexels(from: borderTarget)
        #expect(rgba8Alpha(in: borderPixels, x: 32, y: 10, width: 64) > 0)
        expectNoDifference(rgba8Alpha(in: borderPixels, x: 32, y: 32, width: 64), 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func rgba8Alpha(in pixels: [UInt8], x: Int, y: Int, width: Int) -> UInt8 {
    let pixelOffset = (y * width + x) * 4
    return pixels[pixelOffset + 3]
}
