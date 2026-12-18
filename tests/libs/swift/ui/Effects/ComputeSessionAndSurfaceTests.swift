internal import CoreGraphics
internal import CustomDump
internal import Foundation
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

    @Test func tracksPersistentAllocationsAndTransitionsResidencyPolicies() async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let session = ComputeEffectSession(device: device, residencyPolicy: .resident, label: "Tests.Residency")

        expectNoDifference(session.residency.policy, .resident)
        expectNoDifference(session.residency.trackedAllocationCount, 0)
        expectNoDifference(session.residency.residentAllocationCount, 0)
        expectNoDifference(session.residency.isBoundToRing, false)
        expectNoDifference(session.residency.fallbackError, nil)

        var allocationsCreated = 0
        var firstTexture: (any MTLTexture)?
        var firstBuffer: (any MTLBuffer)?

        let first = try await ring.submit { graph throws(RenderingError) in
            let pair = try session.resources(of: SlotA.self, for: (32, 32), in: graph) { allocator throws(RenderingError) in
                allocationsCreated += 1
                let texture = try allocator.texture(width: 32, height: 32, pixelFormat: .rgba16Float, label: "Tests.PersistentTexture")
                let buffer = try allocator.buffer(of: SIMD4<Float>.self, count: 64, label: "Tests.PersistentBuffer")
                return (texture: texture, buffer: buffer)
            }
            firstTexture = pair.texture
            firstBuffer = pair.buffer
        }
        _ = try await first.completion()

        expectNoDifference(allocationsCreated, 1)
        expectNoDifference(session.residency.state, .resident)
        expectNoDifference(session.residency.trackedAllocationCount, 2)
        expectNoDifference(session.residency.residentAllocationCount, 2)
        #expect(session.residency.allocatedSize > 0)

        let second = try await ring.submit { graph throws(RenderingError) in
            let pair = try session.resources(of: SlotA.self, for: (32, 32), in: graph) { allocator throws(RenderingError) in
                allocationsCreated += 1
                let texture = try allocator.texture(width: 32, height: 32, pixelFormat: .rgba16Float, label: "Tests.UnusedTexture")
                let buffer = try allocator.buffer(of: SIMD4<Float>.self, count: 64, label: "Tests.UnusedBuffer")
                return (texture: texture, buffer: buffer)
            }
            #expect(pair.texture === firstTexture)
            #expect(pair.buffer === firstBuffer)
        }
        _ = try await second.completion()
        expectNoDifference(allocationsCreated, 1)

        session.endResidency()
        expectNoDifference(session.residency.policy, .dormant)
        expectNoDifference(session.residency.state, .dormant)
        expectNoDifference(session.residency.trackedAllocationCount, 2)

        session.setResidencyPolicy(.onDemand)
        expectNoDifference(session.residency.policy, .onDemand)
        expectNoDifference(session.residency.state, .onDemand)
        expectNoDifference(session.residency.residentAllocationCount, 2)

        session.requestResidency()
        expectNoDifference(session.residency.policy, .resident)
        expectNoDifference(session.residency.state, .resident)
        expectNoDifference(session.residency.residentAllocationCount, 2)
    }

    @Test func evictsReplacedAllocationsAndIsolatesScopedResets() async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let session = ComputeEffectSession(device: device, residencyPolicy: .resident, label: "Tests.Scoped")
        let alpha = session.instance("alpha")
        let beta = session.instance("beta")
        let manual = try device.buffer(of: UInt32.self, count: 32, label: "Tests.ManualBuffer")
        try session.track([manual])

        var betaTexture: (any MTLTexture)?
        let initial = try await ring.submit { graph throws(RenderingError) in
            _ = try alpha.resources(of: SlotA.self, for: 16, in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: 16, height: 16, pixelFormat: .r16Float, label: "Tests.Alpha16")
            }
            betaTexture = try beta.resources(of: SlotA.self, for: 32, in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: 32, height: 32, pixelFormat: .r16Float, label: "Tests.Beta32")
            }
        }
        _ = try await initial.completion()
        expectNoDifference(session.residency.trackedAllocationCount, 3)
        expectNoDifference(session.residency.residentAllocationCount, 3)

        var resizedAlpha: (any MTLTexture)?
        let resized = try await ring.submit { graph throws(RenderingError) in
            resizedAlpha = try alpha.resources(of: SlotA.self, for: 64, in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: 64, height: 64, pixelFormat: .r16Float, label: "Tests.Alpha64")
            }
        }
        _ = try await resized.completion()
        expectNoDifference(resizedAlpha?.width, 64)
        expectNoDifference(session.residency.trackedAllocationCount, 3)
        expectNoDifference(session.residency.residentAllocationCount, 3)

        alpha.reset()
        expectNoDifference(session.residency.trackedAllocationCount, 2)
        expectNoDifference(session.residency.residentAllocationCount, 2)

        let afterAlphaReset = try await ring.submit { graph throws(RenderingError) in
            let cachedBeta = try beta.resources(of: SlotA.self, for: 32, in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: 32, height: 32, pixelFormat: .r16Float, label: "Tests.BetaUnexpected")
            }
            #expect(cachedBeta === betaTexture)
        }
        _ = try await afterAlphaReset.completion()

        session.reset()
        expectNoDifference(session.residency.trackedAllocationCount, 1)
        expectNoDifference(session.residency.residentAllocationCount, 1)

        session.untrack([manual])
        expectNoDifference(session.residency.trackedAllocationCount, 0)
        expectNoDifference(session.residency.residentAllocationCount, 0)
    }

    @Test func bindsAndDetachesFrameRingAndRejectsCrossRingUse() async throws {
        let device = try MetalDevice.current
        let ringA = try FrameRing(device: device, depth: .double)
        let ringB = try FrameRing(device: device, depth: .double)
        let session = try ComputeEffectSession(ring: ringA, residencyPolicy: .resident, label: "Tests.RingBound")

        expectNoDifference(session.residency.isBoundToRing, true)
        try session.bind(to: ringA)
        #expect(throws: RenderingError(.unmet(.sameRing))) { try session.bind(to: ringB) }

        let first = try await ringA.submit { graph throws(RenderingError) in
            _ = try session.resources(of: SlotA.self, for: 24, in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: 24, height: 24, pixelFormat: .rgba16Float, label: "Tests.RingTexture")
            }
        }
        _ = try await first.completion()
        expectNoDifference(session.residency.state, .resident)
        expectNoDifference(session.residency.residentAllocationCount, 1)

        await #expect(throws: RenderingError(.unmet(.sameRing))) {
            _ = try await ringB.submit { graph throws(RenderingError) in
                _ = try session.resources(of: SlotA.self, for: 24, in: graph) { allocator throws(RenderingError) in
                    try allocator.texture(width: 24, height: 24, pixelFormat: .rgba16Float, label: "Tests.WrongRing")
                }
            }
        }

        session.detachFromRing()
        expectNoDifference(session.residency.isBoundToRing, false)
        expectNoDifference(session.residency.residentAllocationCount, 1)

        try session.bind(to: ringA)
        expectNoDifference(session.residency.isBoundToRing, true)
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

    @Test func rejectsInvalidSeedArgumentsAndEncodesValidIndirectGrid() throws {
        let device = try MetalDevice.current
        let session = ComputeEffectSession(device: device, label: "Tests.SeedArguments")

        #expect(throws: RenderingError(.unmet(.parameters))) { _ = try session.seedArguments(label: "Tests.Empty") }
        #expect(throws: RenderingError(.unmet(.parameters))) { _ = try session.seedArguments(MTLSize(width: 0, height: 4, depth: 1), label: "Tests.ZeroWidth") }

        let buffer = try session.seedArguments(MTLSize(width: 17, height: 9, depth: 2), label: "Tests.ValidSeed", threadsPerThreadgroup: MTLSize(width: 8, height: 4, depth: 1))
        let record = unsafe buffer.contents().load(as: MTLDispatchThreadsIndirectArguments.self)
        expectNoDifference(record.threadsPerGrid.0, 17)
        expectNoDifference(record.threadsPerGrid.1, 9)
        expectNoDifference(record.threadsPerGrid.2, 2)
        expectNoDifference(record.threadsPerThreadgroup.0, 8)
        expectNoDifference(record.threadsPerThreadgroup.1, 4)
        expectNoDifference(record.threadsPerThreadgroup.2, 1)
    }
}

struct SurfaceCapabilitiesAndTimingTests {
    @Test func downgradesCapabilitiesAndReportsExactFallbacks() {
        let sdrDisplay = SurfaceDisplayMetrics(
            maximumFramesPerSecond: 60, minimumRefreshInterval: 1.0 / 60.0, maximumRefreshInterval: 1.0 / 60.0, updateGranularity: 1.0 / 60.0, currentEDRHeadroom: 1.0,
            potentialEDRHeadroom: 1.0, referenceEDRHeadroom: 0, backingScaleFactor: 2.0)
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
            capabilities.fallbacks(for: configuration),
            [.metal4Unavailable, .standardDynamicRange, .reducedPrecisionIntermediate, .perSubmissionResidency, .clampedFrameRate(maximumHz: 60)])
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

    @Test func resolvesFrameLatencyByCadenceTransactionAndOverride() {
        let capabilities = SurfaceCapabilities(
            supportsMetal4: true, supportsResidencySets: true, supports32BitFloatFiltering: true, supportsRaytracing: true, hasUnifiedMemory: true, recommendedMaxWorkingSetSize: 4 << 30,
            maximumConcurrentCompilationTaskCount: 4, maxThreadsPerThreadgroup: SIMD3(1024, 1024, 64))

        let asyncTriple = MetalSurfaceConfiguration(presentsWithTransaction: false, ringDepth: .triple)
        let transactionalTriple = MetalSurfaceConfiguration(presentsWithTransaction: true, ringDepth: .triple)
        let explicit = MetalSurfaceConfiguration(ringDepth: .triple, preferredFrameLatency: 2)
        let clamped = MetalSurfaceConfiguration(ringDepth: .triple, preferredFrameLatency: 9)
        let invalid = MetalSurfaceConfiguration(ringDepth: .triple, preferredFrameLatency: .nan)

        expectNoDifference(capabilities.resolvedFrameLatency(for: asyncTriple, cadence: .display), 3)
        expectNoDifference(capabilities.resolvedFrameLatency(for: asyncTriple, cadence: .demand), 1)
        expectNoDifference(capabilities.resolvedFrameLatency(for: transactionalTriple, cadence: .display), 1)
        expectNoDifference(capabilities.resolvedFrameLatency(for: explicit, cadence: .display), 2)
        expectNoDifference(capabilities.resolvedFrameLatency(for: clamped, cadence: .display), 3)
        expectNoDifference(capabilities.resolvedFrameLatency(for: invalid, cadence: .display), 3)
    }

    @Test func frameTimingComputesGpuBudgetClampedElapsedAndDeadlineRemaining() {
        let timing = EffectContext.FrameTiming(presentationTimestamp: 10.016, submissionDeadline: 10.004, elapsed: 0.25, nominalInterval: 1.0 / 120.0)
        #expect(abs((timing.gpuBudget ?? 0) - 0.012) < 1e-6)
        expectNoDifference(timing.clampedElapsed(maximum: 0.05), 0.05)
        #expect(abs((timing.remainingUntilDeadline(at: 10.001) ?? 0) - 0.003) < 1e-6)
        expectNoDifference(timing.remainingUntilDeadline(at: 10.005), 0)

        let sanitized = EffectContext.FrameTiming(presentationTimestamp: .nan, submissionDeadline: .infinity, elapsed: -2, nominalInterval: 0)
        expectNoDifference(sanitized.presentationTimestamp, 0)
        expectNoDifference(sanitized.submissionDeadline, nil)
        expectNoDifference(sanitized.elapsed, 0)
        expectNoDifference(sanitized.nominalInterval, nil)
        expectNoDifference(sanitized.gpuBudget, nil)
    }

    @Test func surfaceRenderClockClampsHitchesAndToleratesBeatJitter() {
        let configuration = MetalSurfaceConfiguration(presentation: .afterMinimumDuration(1.0 / 30.0), maximumFrameDelta: 0.1)
        var clock = SurfaceRenderClock()

        let first = clock.advancing(presentation: 1.0, deadline: 0.992, context: .idle, configuration: configuration, budget: .full, nominalInterval: 1.0 / 30.0)
        clock = first.clock
        expectNoDifference(first.context.time, 0)
        expectNoDifference(first.context.frameTiming?.elapsed, 0)
        expectNoDifference(first.context.frameTiming?.nominalInterval, 1.0 / 30.0)

        expectNoDifference(clock.admits(presentation: 1.016, configuration: configuration), false)
        expectNoDifference(clock.admits(presentation: 1.0 + (1.0 / 30.0) - 0.0003, configuration: configuration), true)

        let afterHitch = clock.advancing(presentation: 1.6, deadline: 1.592, context: .idle, configuration: configuration, budget: .full, nominalInterval: 1.0 / 30.0)
        clock = afterHitch.clock
        expectNoDifference(afterHitch.context.frameTiming?.elapsed, 0.1)
        #expect(abs(afterHitch.context.time - 0.1) < 1e-9)

        clock = clock.paused
        let resumed = clock.advancing(presentation: 5.0, deadline: 4.992, context: .idle, configuration: configuration, budget: .full)
        expectNoDifference(resumed.context.frameTiming?.elapsed, 0)
        #expect(abs(resumed.context.time - 0.1) < 1e-9)
    }

    @Test func surfaceEffectClockProducesBoundedFrameTimingAcrossPauseAndResume() {
        var clock = SurfaceEffectClock()
        clock.setRunning(true, at: 2.0)

        let first = clock.sample(at: 2.5, maximumStep: 0.1, nominalInterval: 1.0 / 60.0)
        #expect(abs(first.time - 0.5) < 1e-9)
        expectNoDifference(first.timing.elapsed, 0.1)
        expectNoDifference(first.timing.nominalInterval, 1.0 / 60.0)

        clock.setRunning(false, at: 2.6)
        let paused = clock.sample(at: 4.0, maximumStep: 0.1)
        #expect(abs(paused.time - 0.6) < 1e-9)
        expectNoDifference(paused.timing.elapsed, 0)

        clock.setRunning(true, at: 4.0)
        let resumed = clock.sample(at: 4.02, maximumStep: 0.1)
        #expect(abs(resumed.time - 0.62) < 1e-9)
        #expect(abs(resumed.timing.elapsed - 0.02) < 1e-9)
    }
}
