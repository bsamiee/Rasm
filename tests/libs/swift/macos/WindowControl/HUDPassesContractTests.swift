import CustomDump
import Effects
import Encoding
import Foundation
import Metal
import Rendering
import QuartzCore
internal import ShaderLayout
import Tagged
import TestSupport
import Testing
@testable internal import WindowControl
import Desktop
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
                RadialMenuUniforms.self, against: uniforms,
                expectedOffsets: [
                    "viewport": try #require(MemoryLayout<RadialMenuUniforms>.offset(of: \.viewport)), "primary_color": try #require(MemoryLayout<RadialMenuUniforms>.offset(of: \.primaryColor)),
                    "center": try #require(MemoryLayout<RadialMenuUniforms>.offset(of: \.center)), "time": try #require(MemoryLayout<RadialMenuUniforms>.offset(of: \.time)),
                    "flags": try #require(MemoryLayout<RadialMenuUniforms>.offset(of: \.flags)), "commit_radius": try #require(MemoryLayout<RadialMenuUniforms>.offset(of: \.commitRadius)),
                    "sector_cosine": try #require(MemoryLayout<RadialMenuUniforms>.offset(of: \.sectorCosine)), "ring_origin": try #require(MemoryLayout<RadialMenuUniforms>.offset(of: \.ringOrigin))
                ])
        case .zoneQuad, .zoneField:
            let uniforms = try BufferBindingContract(in: fragmentBindings, index: 0)
            try MetalOracleHarness.verifyStructLayout(
                ZonePassUniforms.self, against: uniforms,
                expectedOffsets: [
                    "viewport": try #require(MemoryLayout<ZonePassUniforms>.offset(of: \.viewport)), "glow_color": try #require(MemoryLayout<ZonePassUniforms>.offset(of: \.glowColor)),
                    "shadow_color": try #require(MemoryLayout<ZonePassUniforms>.offset(of: \.shadowColor)), "morph_k": try #require(MemoryLayout<ZonePassUniforms>.offset(of: \.morphK)),
                    "appearance": try #require(MemoryLayout<ZonePassUniforms>.offset(of: \.appearance)), "flags": try #require(MemoryLayout<ZonePassUniforms>.offset(of: \.flags))
                ])
            let instance = try BufferBindingContract(in: fragmentBindings, index: 1)
            try MetalOracleHarness.verifyStructLayout(
                ZoneInstance.self, against: instance,
                expectedOffsets: [
                    "bounds": try #require(MemoryLayout<ZoneInstance>.offset(of: \.bounds)), "corner_radii": try #require(MemoryLayout<ZoneInstance>.offset(of: \.cornerRadii)),
                    "fill_color": try #require(MemoryLayout<ZoneInstance>.offset(of: \.fillColor)), "border_width": try #require(MemoryLayout<ZoneInstance>.offset(of: \.borderWidth)),
                    "progress": try #require(MemoryLayout<ZoneInstance>.offset(of: \.progress)), "state_flags": try #require(MemoryLayout<ZoneInstance>.offset(of: \.stateFlags))
                ])
        case .tilingGuide:
            let uniforms = try BufferBindingContract(in: vertexBindings, index: 0)
            try MetalOracleHarness.verifyStructLayout(
                ZonePassUniforms.self, against: uniforms,
                expectedOffsets: ["viewport": try #require(MemoryLayout<ZonePassUniforms>.offset(of: \.viewport)), "flags": try #require(MemoryLayout<ZonePassUniforms>.offset(of: \.flags))])
            let guide = try BufferBindingContract(in: fragmentBindings, index: 1)
            try MetalOracleHarness.verifyStructLayout(
                TilingGuideInstance.self, against: guide,
                expectedOffsets: [
                    "bounds": try #require(MemoryLayout<TilingGuideInstance>.offset(of: \.bounds)), "primary_color": try #require(MemoryLayout<TilingGuideInstance>.offset(of: \.primaryColor)),
                    "line_width": try #require(MemoryLayout<TilingGuideInstance>.offset(of: \.lineWidth)), "kind": try #require(MemoryLayout<TilingGuideInstance>.offset(of: \.kind)),
                    "active_sector": try #require(MemoryLayout<TilingGuideInstance>.offset(of: \.activeSector))
                ])
        case .focusBorder:
            let uniforms = try BufferBindingContract(in: fragmentBindings, index: 0)
            try MetalOracleHarness.verifyStructLayout(
                FocusBorderUniforms.self, against: uniforms,
                expectedOffsets: [
                    "viewport": try #require(MemoryLayout<FocusBorderUniforms>.offset(of: \.viewport)), "time": try #require(MemoryLayout<FocusBorderUniforms>.offset(of: \.time)),
                    "hdr_boost": try #require(MemoryLayout<FocusBorderUniforms>.offset(of: \.hdrBoost)), "style": try #require(MemoryLayout<FocusBorderUniforms>.offset(of: \.style)),
                    "flags": try #require(MemoryLayout<FocusBorderUniforms>.offset(of: \.flags))
                ])
            let instance = try BufferBindingContract(in: fragmentBindings, index: 1)
            try MetalOracleHarness.verifyStructLayout(
                FocusBorderInstance.self, against: instance,
                expectedOffsets: [
                    "bounds": try #require(MemoryLayout<FocusBorderInstance>.offset(of: \.bounds)), "corner_radii": try #require(MemoryLayout<FocusBorderInstance>.offset(of: \.cornerRadii)),
                    "primary_color": try #require(MemoryLayout<FocusBorderInstance>.offset(of: \.primaryColor)), "thickness": try #require(MemoryLayout<FocusBorderInstance>.offset(of: \.thickness)),
                    "progress": try #require(MemoryLayout<FocusBorderInstance>.offset(of: \.progress)), "alignment": try #require(MemoryLayout<FocusBorderInstance>.offset(of: \.alignment)),
                    "flags": try #require(MemoryLayout<FocusBorderInstance>.offset(of: \.flags))
                ])
        case .windowProxy:
            let uniforms = try BufferBindingContract(in: fragmentBindings, index: 0)
            try MetalOracleHarness.verifyStructLayout(
                WindowProxyUniforms.self, against: uniforms,
                expectedOffsets: [
                    "viewport": try #require(MemoryLayout<WindowProxyUniforms>.offset(of: \.viewport)), "rim_color": try #require(MemoryLayout<WindowProxyUniforms>.offset(of: \.rimColor)),
                    "shadow_color": try #require(MemoryLayout<WindowProxyUniforms>.offset(of: \.shadowColor)), "burn_color": try #require(MemoryLayout<WindowProxyUniforms>.offset(of: \.burnColor)),
                    "shadow_feather": try #require(MemoryLayout<WindowProxyUniforms>.offset(of: \.shadowFeather)),
                    "shadow_offset": try #require(MemoryLayout<WindowProxyUniforms>.offset(of: \.shadowOffset)), "mode": try #require(MemoryLayout<WindowProxyUniforms>.offset(of: \.mode)),
                    "flags": try #require(MemoryLayout<WindowProxyUniforms>.offset(of: \.flags))
                ])
            let instance = try BufferBindingContract(in: fragmentBindings, index: 1)
            try MetalOracleHarness.verifyStructLayout(
                WindowProxyInstance.self, against: instance,
                expectedOffsets: [
                    "bounds": try #require(MemoryLayout<WindowProxyInstance>.offset(of: \.bounds)), "target_bounds": try #require(MemoryLayout<WindowProxyInstance>.offset(of: \.targetBounds)),
                    "uv_bounds": try #require(MemoryLayout<WindowProxyInstance>.offset(of: \.uvBounds)), "corner_radii": try #require(MemoryLayout<WindowProxyInstance>.offset(of: \.cornerRadii)),
                    "progress": try #require(MemoryLayout<WindowProxyInstance>.offset(of: \.progress)), "opacity": try #require(MemoryLayout<WindowProxyInstance>.offset(of: \.opacity)),
                    "edge": try #require(MemoryLayout<WindowProxyInstance>.offset(of: \.edge)), "flags": try #require(MemoryLayout<WindowProxyInstance>.offset(of: \.flags))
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
        let subA = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in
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
        let subB = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in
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
        expectNoDifference(instance.abi.cornerRadii, SIMD4<Float>(2, 6, 10, 18))

        let harness = try MetalOracleHarness()
        _ = try await HUDPipelineRegistry.shared.prewarm(.zoneQuad(appearance: .custom), pixelFormat: .rgba8Unorm, device: harness.device).get()
        let target = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let ring = try FrameRing(device: harness.device)
        let viewport = HUDOverlayViewport(size: CGSize(width: 64, height: 64), pixelScale: 1)
        let gpuInstance = ZoneInstanceInput(
            bounds: CGRect(x: 0, y: 0, width: 64, height: 64), fillColor: SIMD4(1, 0, 0, 1), accentColor: SIMD4(1, 0, 0, 1), borderColor: .zero,
            cornerRadii: BezelRadii(topLeading: 0, topTrailing: 0, bottomLeading: 28, bottomTrailing: 0), borderWidth: 0, glowRadius: 0, progress: 1)
        let passInput = ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: [gpuInstance], shadowFeather: 0, hdrBoost: 0, glassRimIntensity: 0, appearance: .custom)
        let sub = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.zoneQuads(passInput)], viewport: viewport, target: target) }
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
        expectNoDifference(sliceInput.abi(in: viewport).zoneOffset, 1)
        expectNoDifference(sliceInput.abi(in: viewport).zoneCount, 1)

        let overOffsetInput = ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: [first, second], zoneOffset: 5, appearance: .custom)
        expectNoDifference(overOffsetInput.abi(in: viewport).zoneOffset, 2)
        expectNoDifference(overOffsetInput.abi(in: viewport).zoneCount, 0)

        let harness = try MetalOracleHarness()
        _ = try await HUDPipelineRegistry.shared.prewarm(.zoneField(appearance: .custom), pixelFormat: .rgba8Unorm, device: harness.device).get()
        let target = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm)
        let ring = try FrameRing(device: harness.device)
        let sub = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.zoneField(sliceInput)], viewport: viewport, target: target) }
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
        let radialInput = RadialMenuUniforms(
            viewport: viewport.abi, primaryColor: SIMD4(0.2, 0.6, 1, 0.9), secondaryColor: SIMD4(0.1, 0.3, 0.7, 0.7), borderColor: SIMD4(1, 1, 1, 0.8), glowColor: SIMD4(0.3, 0.7, 1, 0.5),
            center: SIMD2(32, 32), pointer: SIMD2(32, 10), sectorAxis: SIMD2(0, -1), sectorCosine: 0.8, commitRadius: 6, time: 0, progress: 1, innerRadius: 12, outerRadius: 28, cornerRadius: 28,
            borderWidth: 1, deadzoneRadius: 6, ringStepWidth: 4, rimIntensity: 0.4, rippleAmplitude: 0.1, hdrBoost: 0, entryScale: 0.84, ringIndex: 0, maxVisitedRing: 0, segmentCount: 4,
            flags: [.hasSelection], ringOrigin: 12, reserved: (0, 0, 0))
        let radialSub = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.radialMenu(radialInput)], viewport: viewport, target: radialTarget) }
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
        let guideSub = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.tilingGuides([guideInstance])], viewport: viewport, target: guideTarget) }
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
        let zoneSub = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.zoneQuads(zonePassInput)], viewport: viewport, target: zoneTarget) }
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
        let composedSub = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in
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
                FocusBorderInstance(
                    bounds: SIMD4(12, 12, 40, 40), cornerRadii: SIMD4(repeating: 6), primaryColor: SIMD4(0.2, 0.7, 1, 1), secondaryColor: SIMD4(1, 0.4, 0.7, 1), glowColor: SIMD4(0.2, 0.7, 1, 0.6),
                    thickness: 4, glowRadius: 0, progress: 1, animationSpeed: 1, railOffset: 0, railSpan: 0, alignment: .outside, flags: [])
            ], style: .rotatingGradient)
        let borderSub = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in try graph.hudPass([.focusBorders(borderInput)], viewport: viewport, target: borderTarget) }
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
