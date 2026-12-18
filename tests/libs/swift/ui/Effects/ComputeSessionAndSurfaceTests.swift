internal import CustomDump
internal import Interface
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [SUITES] --------------------------------------------------------------------------

@Suite(.tags(.metal), .metal4) struct ComputeSessionResidencyTests {
    private enum SlotA {}
    private enum SlotB {}

    @Test func resizingOneScopeLeavesTheOtherTextureResident() async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let session = ComputeEffectSession(device: device, residencyPolicy: .resident, label: "Tests.Scoped")
        let alpha = session.instance("alpha")
        let beta = session.instance("beta")
        let manual = try device.buffer(of: UInt32.self, count: 32, label: "Tests.ManualBuffer")
        try session.track([manual])

        func texture(in scope: ComputeEffectSession, side: Int, graph: borrowing PassGraph) throws(RenderingError) -> any MTLTexture {
            try scope.resources(of: SlotA.self, for: side, in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: side, height: side, pixelFormat: .r16Float, label: "Tests.ScopedTexture")
            }
        }

        var betaTexture: (any MTLTexture)?
        let initial = try await ring.submit { graph throws(RenderingError) in
            _ = try texture(in: alpha, side: 16, graph: graph)
            betaTexture = try texture(in: beta, side: 32, graph: graph)
        }
        _ = try await initial.completion()
        expectNoDifference(session.residency.residentAllocationCount, 3)

        let resized = try await ring.submit { graph throws(RenderingError) in
            let replacement = try texture(in: alpha, side: 64, graph: graph)
            expectNoDifference(replacement.width, 64)
        }
        _ = try await resized.completion()
        expectNoDifference(session.residency.trackedAllocationCount, 3)

        alpha.reset()
        expectNoDifference(session.residency.residentAllocationCount, 2)

        let afterAlphaReset = try await ring.submit { graph throws(RenderingError) in
            let cachedBeta = try texture(in: beta, side: 32, graph: graph)
            #expect(cachedBeta === betaTexture)
        }
        _ = try await afterAlphaReset.completion()

        session.reset()
        expectNoDifference(session.residency.residentAllocationCount, 1)

        session.untrack([manual])
        expectNoDifference(session.residency.residentAllocationCount, 0)
    }

    @Test func rejectsEncodingOnASecondFrameRing() async throws {
        let device = try MetalDevice.current
        let ringA = try FrameRing(device: device, depth: .double)
        let ringB = try FrameRing(device: device, depth: .double)
        let session = try ComputeEffectSession(ring: ringA, residencyPolicy: .resident, label: "Tests.RingBound")

        func encode(_ graph: inout PassGraph) throws(RenderingError) {
            _ = try session.resources(of: SlotA.self, for: 24, in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: 24, height: 24, pixelFormat: .rgba16Float, label: "Tests.RingTexture")
            }
        }
        let submitted = try await ringA.submit(encode: encode)
        _ = try await submitted.completion()

        await #expect(throws: RenderingError(.unmet(.sameRing))) { _ = try await ringB.submit(encode: encode) }
    }

    @Test func deduplicatesRootStorageAndSkipsMemorylessTextures() throws {
        let device = try MetalDevice.current
        let session = ComputeEffectSession(device: device, residencyPolicy: .resident, label: "Tests.Deduplication")
        let parent = try session.makeTexture(width: 32, height: 32, pixelFormat: .rgba16Float, label: "Tests.Parent")
        let view = try #require(parent.makeTextureView(pixelFormat: parent.pixelFormat))
        let memorylessDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 16, height: 16, mipmapped: false)
        memorylessDescriptor.storageMode = .memoryless
        memorylessDescriptor.usage = .renderTarget
        let memoryless = try #require(device.makeTexture(descriptor: memorylessDescriptor))

        try session.track([parent, view, memoryless])
        expectNoDifference(session.residency.trackedAllocationCount, 1)
        expectNoDifference(session.residency.residentAllocationCount, 1)

        session.untrack([parent, view])
        expectNoDifference(session.residency.trackedAllocationCount, 0)
        expectNoDifference(session.residency.residentAllocationCount, 0)
    }

    @Test func supportsReentrantAllocatorWithoutDeadlock() async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let session = ComputeEffectSession(device: device, residencyPolicy: .resident, label: "Tests.Reentrant")

        let ticket = try await ring.submit { graph throws(RenderingError) in
            _ = try session.instance("outer").resources(of: SlotA.self, for: 16, in: graph) { allocator throws(RenderingError) in
                let inner = try session.instance("inner").resources(of: SlotB.self, for: 8, in: graph) { innerAllocator throws(RenderingError) in
                    try innerAllocator.buffer(of: UInt32.self, count: 8, label: "Tests.InnerBuffer")
                }
                let outer = try allocator.texture(width: 16, height: 16, pixelFormat: .r16Float, label: "Tests.OuterTexture")
                return (outer, inner)
            }
        }
        _ = try await ticket.completion()
        expectNoDifference(session.residency.trackedAllocationCount, 2)
        expectNoDifference(session.residency.residentAllocationCount, 2)
    }
}

struct SurfaceCapabilitiesAndTimingTests {
    @Test func downgradesCapabilitiesAndReportsExactFallbacks() {
        let sdrDisplay = SurfaceDisplayMetrics(
            maximumFramesPerSecond: 60, minimumRefreshInterval: 1.0 / 60.0, maximumRefreshInterval: 1.0 / 60.0, updateGranularity: 1.0 / 60.0, currentEDRHeadroom: 1.0, potentialEDRHeadroom: 1.0,
            referenceEDRHeadroom: 0, backingScaleFactor: 2.0)
        let capabilities = SurfaceCapabilities(
            supportsMetal4: false, supportsResidencySets: false, supports32BitFloatFiltering: false, supportsRaytracing: false, hasUnifiedMemory: true, recommendedMaxWorkingSetSize: 1 << 30,
            maximumConcurrentCompilationTaskCount: 4, maxThreadsPerThreadgroup: SIMD3(1024, 1024, 64), display: sdrDisplay)
        let requestedPixels = PixelContract(drawablePixelFormat: .rgba32Float, colorSpace: .extendedLinearDisplayP3, dynamicRange: .edr(headroom: 3.0))
        let configuration = MetalSurfaceConfiguration(pixels: requestedPixels, preferredMinimumFrameRate: 30, preferredMaximumFrameRate: 120, preferredFrameRate: 120)

        let resolvedPixels = capabilities.resolvedPixels(for: requestedPixels)
        expectNoDifference(resolvedPixels.drawablePixelFormat, .rgba16Float)
        expectNoDifference(resolvedPixels.dynamicRange, .sdr)
        expectNoDifference(capabilities.preferredDynamicRange(for: requestedPixels, preference: nil, budget: .full), .standard)
        expectNoDifference(capabilities.resolvedHeadroom(for: requestedPixels, dynamicRange: .standard), 1.0)

        let range = capabilities.resolvedFrameRateRange(for: configuration, renderActivity: .active, budget: .full)
        expectNoDifference(range.maximum, 60)
        expectNoDifference(range.preferred, 60)
        expectNoDifference(range.minimum, 30)

        expectNoDifference(
            capabilities.fallbacks(for: configuration), [.metal4Unavailable, .standardDynamicRange, .reducedPrecisionIntermediate, .perSubmissionResidency, .clampedFrameRate(maximumHz: 60)])
    }

    @Test func resolvesDynamicRangeAndHeadroomAcrossFocusAndBudget() {
        let proMotionEDR = SurfaceDisplayMetrics(
            maximumFramesPerSecond: 120, minimumRefreshInterval: 1.0 / 120.0, maximumRefreshInterval: 1.0 / 24.0, updateGranularity: 0, currentEDRHeadroom: 2.5, potentialEDRHeadroom: 4.0,
            referenceEDRHeadroom: 2.0, backingScaleFactor: 2.0)
        let capabilities = SurfaceCapabilities(
            supportsMetal4: true, supportsResidencySets: true, supports32BitFloatFiltering: true, supportsRaytracing: true, hasUnifiedMemory: true, recommendedMaxWorkingSetSize: 8 << 30,
            maximumConcurrentCompilationTaskCount: 8, maxThreadsPerThreadgroup: SIMD3(1024, 1024, 64), display: proMotionEDR)
        let requested = PixelContract(dynamicRange: .edr(headroom: 6.0))

        expectNoDifference(proMotionEDR.supportsVariableRefreshRate, true)
        expectNoDifference(proMotionEDR.supportsExtendedDynamicRange, true)
        expectNoDifference(capabilities.resolvedPixels(for: requested).dynamicRange, .edr(headroom: 4.0))
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: nil, budget: .full, isFocused: true), .high)
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: nil, budget: .full, isFocused: false), .constrainedHigh)
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: nil, budget: .balanced, isFocused: true), .constrainedHigh)
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: .automatic, budget: .balanced, isFocused: false), .automatic)
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: .high, budget: .minimal, isFocused: true), .standard)
        expectNoDifference(capabilities.resolvedHeadroom(for: requested, dynamicRange: .high), 4.0)
        expectNoDifference(capabilities.resolvedHeadroom(for: requested, dynamicRange: .standard), 1.0)
        expectNoDifference(capabilities.fallbacks(for: MetalSurfaceConfiguration(pixels: requested, preferredMaximumFrameRate: 120)), [])
    }

    @Test func surfaceRenderClockClampsHitchesAndToleratesBeatJitter() {
        let configuration = MetalSurfaceConfiguration(presentation: .afterMinimumDuration(1.0 / 30.0), maximumFrameDelta: 0.1)
        let interval = 1.0 / 30.0
        let first = SurfaceRenderClock().advancing(presentation: 1.0, deadline: 0.992, context: .idle, configuration: configuration, budget: .full, nominalInterval: interval)
        #expect(!first.clock.admits(presentation: 1.016, configuration: configuration))
        #expect(first.clock.admits(presentation: 1.0 + interval - 0.0003, configuration: configuration))

        let afterHitch = first.clock.advancing(presentation: 1.6, deadline: 1.592, context: .idle, configuration: configuration, budget: .full, nominalInterval: interval)
        expectNoDifference(afterHitch.context.frameTiming?.elapsed, 0.1)
        let hitchTimingError = abs(afterHitch.context.time - 0.1)
        #expect(hitchTimingError < 1e-9)

        let resumed = afterHitch.clock.paused.advancing(presentation: 5.0, deadline: 4.992, context: .idle, configuration: configuration, budget: .full)
        expectNoDifference(resumed.context.frameTiming?.elapsed, 0)
        let resumedTimingError = abs(resumed.context.time - 0.1)
        #expect(resumedTimingError < 1e-9)
    }
}
