import Appearance
import CoreGraphics
@testable import Effects
import Foundation
@unsafe @preconcurrency import Metal
import MetalPipeline
import Motion
import SwiftUI
import TestSupport
import Testing

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Effects Unit & Hardware Oracle Tests")
struct EffectsOracleTests {
    @SurfaceEffectBuilder
    private static func composedFour() -> some SurfaceEffect {
        SurfaceFinishEffect.foil(variant: .etched)
        SurfaceFinishEffect.glitter(density: 64)
        SurfaceFinishEffect.specularSweep(progress: 0.5)
        BlurEffect.backdrop(radius: 14)
    }

    @SurfaceEffectBuilder
    private static func composedTwenty() -> some SurfaceEffect {
        SurfaceFinishEffect.foil()
        SurfaceFinishEffect.glitter()
        SurfaceFinishEffect.metallicCoat(preset: .gold)
        SurfaceFinishEffect.specularSweep(progress: 0.2)
        LightingEffect.backlitIconTile()
        WarpEffect.parametricDisplacement()
        WarpEffect.projectionReproject()
        WarpEffect.curvedEdgeScroll()
        ColorGradeEffect.colorMixer()
        ColorGradeEffect.parametricCurves()
        FieldEffect.sdfComposer()
        BlurEffect.gaussian()
        OpticsEffect.adaptiveSharpen()
        GlassEffect.enclosureBevel()
        LiquidDynamicsEffect.waterCaustics()
        SimulatedWarpEffect.meshDeform()
        CompositeEffect.vignette()
        FilmEffect.grain()
        QuantizeEffect.dither()
        ParticleEffect.fluidDust()
    }

    @Test("SurfaceEffectBuilder composes unbounded PairedEffect chains and flags without a 16-pass cap")
    func surfaceEffectBuilderComposition() {
        let empty = SurfaceEffectBuilder.buildBlock()
        let emptyOK = empty.resolvedPasses(in: CGSize(width: 100, height: 100), context: .idle, budget: .full).isEmpty
        #expect(emptyOK)

        let four = Self.composedFour()
        #expect(four.requiresClock)
        #expect(four.degradesOnReduceTransparency)
        let fourFull = four.resolvedPasses(in: CGSize(width: 200, height: 120), context: .idle, budget: .full).count == 4
        let fourMinimal = four.resolvedPasses(in: CGSize(width: 200, height: 120), context: .idle, budget: .minimal).isEmpty
        #expect(fourFull)
        #expect(fourMinimal)

        let optionalIncluded = SurfaceEffectBuilder.buildOptional(WarpEffect.embossRelief())
        let optionalSkipped: OptionalEffect<WarpEffect> = SurfaceEffectBuilder.buildOptional(nil)
        let includedOK = optionalIncluded.resolvedPasses(in: CGSize(width: 64, height: 64), context: .idle, budget: .full).count == 1
        let skippedOK = optionalSkipped.resolvedPasses(in: CGSize(width: 64, height: 64), context: .idle, budget: .full).isEmpty
        #expect(includedOK)
        #expect(skippedOK)

        let twenty = Self.composedTwenty()
        let twentyOK = twenty.resolvedPasses(in: CGSize(width: 200, height: 120), context: .idle, budget: .full).count == 20
        #expect(twentyOK)
    }

    @Test("EffectBudget resolves thermal, low-power, renderActivity, and motionPolicy matrix")
    func effectBudgetMatrix() {
        let fullOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .nominal, lowPowerMode: false) == .full
        let fairOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .fair, lowPowerMode: false) == .balanced
        let lowPowerOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .nominal, lowPowerMode: true) == .balanced
        let throttledOK = EffectBudget.resolve(renderActivity: .throttled(hz: 30), motionPolicy: .system, thermalState: .nominal, lowPowerMode: false) == .balanced
        let pausedOK = EffectBudget.resolve(renderActivity: .paused, motionPolicy: .system, thermalState: .nominal, lowPowerMode: false) == .paused
        let reducedOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .reduced, thermalState: .nominal, lowPowerMode: false) == .reduced
        let seriousOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .serious, lowPowerMode: false) == .reduced
        let disabledOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .disabled, thermalState: .nominal, lowPowerMode: false) == .minimal
        let criticalOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .critical, lowPowerMode: false) == .minimal
        let durationOK = EffectBudget.reduced.transitionDuration == MotionScale.reducedDuration
        #expect(fullOK)
        #expect(fairOK)
        #expect(lowPowerOK)
        #expect(throttledOK)
        #expect(pausedOK)
        #expect(reducedOK)
        #expect(seriousOK)
        #expect(disabledOK)
        #expect(criticalOK)
        #expect(!EffectBudget.minimal.permitsShaders)
        #expect(durationOK)
    }

    @Test("GPUCircuitBreaker trips after 3 consecutive >8ms commits and resets on healthy commit")
    func circuitBreakerStateMachine() {
        var breaker = GPUCircuitBreaker(frameBudgetSeconds: 0.008, tripConsecutiveOverruns: 3, cooldownFrames: 4)
        #expect(!breaker.isTripped)
        let initialAttempt = breaker.shouldAttemptFrame()
        #expect(initialAttempt)

        breaker.recordCommitDuration(0.012)
        breaker.recordCommitDuration(0.010)
        #expect(!breaker.isTripped)

        breaker.recordCommitDuration(0.009)
        let overrunsOK = breaker.totalOverruns == 3
        #expect(breaker.isTripped)
        #expect(overrunsOK)

        let skipped = (0..<4).map { _ in breaker.shouldAttemptFrame() }
        let skipsMatch = skipped == [false, false, false, false]
        let isHalfOpen = breaker.phase == .halfOpen
        #expect(skipsMatch)
        #expect(isHalfOpen)
        let probeAttempt = breaker.shouldAttemptFrame()
        #expect(probeAttempt)

        breaker.recordCommitDuration(0.002)
        let recovered = !breaker.isTripped && breaker.phase == .closed && breaker.consecutiveOverruns == 0
        #expect(recovered)
    }

    @Test("LumaHysteresis enforces 0.4...0.6 deadband")
    func lumaHysteresisDeadband() {
        var hysteresis = LumaHysteresis(initial: .dark)
        let step1 = hysteresis.update(luminance: 0.55) == .dark
        let step2 = hysteresis.update(luminance: 0.60) == .light
        let step3 = hysteresis.update(luminance: 0.45) == .light
        let step4 = hysteresis.update(luminance: 0.40) == .dark
        let step5 = hysteresis.update(luminance: .nan) == .dark
        #expect(step1)
        #expect(step2)
        #expect(step3)
        #expect(step4)
        #expect(step5)
    }

    @Test("Tight algebraic maxSampleOffset bounds across optics, caustics, emboss, and ripple")
    func sampleOffsetContracts() {
        let size = CGSize(width: 240, height: 160)
        if case .layer(_, let fringeOffset) = OpticsEffect.chromaticFringe(separation: 10).inlinePass(in: size, context: .idle, budget: .full) {
            let valid = abs(fringeOffset.width - 16.82) < 0.01
            #expect(valid)
        } else {
            Issue.record("Expected layer pass for chromaticFringe")
        }

        if case .layer(_, let embossOffset) = WarpEffect.embossRelief(strength: 2.0).inlinePass(in: size, context: .idle, budget: .full) {
            let valid = embossOffset == CGSize(width: 1, height: 1)
            #expect(valid)
        } else {
            Issue.record("Expected layer pass for embossRelief")
        }

        if case .layer(_, let causticOffset) = LiquidDynamicsEffect.waterCaustics(scale: 5, amplitude: 8).inlinePass(in: size, context: .idle, budget: .full) {
            let valid = abs(causticOffset.width - 323.2) < 0.1
            #expect(valid)
        } else {
            Issue.record("Expected layer pass for waterCaustics")
        }

        let waveIndices = Array(0..<12)
        let manyWaves = waveIndices.map { (index: Int) -> WarpEffect.RippleWave in
            let amp = CGFloat(index + 1)
            return WarpEffect.RippleWave(amplitude: amp)
        }
        if case .layer(_, let rippleOffset) = WarpEffect.ripple(waves: manyWaves).inlinePass(in: size, context: .idle, budget: .full) {
            let valid = rippleOffset == CGSize(width: 36, height: 36)
            #expect(valid)
        } else {
            Issue.record("Expected layer pass for ripple")
        }
    }

    @Test("SurfaceLumaSensor downsamples to maxAnalysisDimension and computes Rec.709 luminance on live Metal 4 GPU")
    func liveGPULumaSensor() async throws {
        let maybeClamped = SurfaceLumaSensor.analysisDimensions(width: 6016, height: 3384, limit: 256)
        let clamped = try #require(maybeClamped)
        let clampedOK = clamped.width == 256 && clamped.height == 144
        #expect(clampedOK)

        let harness = try MetalOracleHarness()
        let sensor = try SurfaceLumaSensor(device: harness.device, maxAnalysisDimension: 128)
        let limitOK = sensor.maxAnalysisDimension == 128
        #expect(limitOK)
        let defaultSensor = try #require(SurfaceLumaSensor())
        let defaultLimitOK = defaultSensor.maxAnalysisDimension == SurfaceLumaSensor.defaultMaxAnalysisDimension
        #expect(defaultLimitOK)

        let whiteTexture = try makeSolidTexture(harness: harness, width: 32, height: 32, rgba: (255, 255, 255, 255))
        let redTexture = try makeSolidTexture(harness: harness, width: 32, height: 32, rgba: (255, 0, 0, 255))
        async let whiteMeasurement = sensor.measureLuminance(of: whiteTexture)
        async let redMeasurement = sensor.measureLuminance(of: redTexture)
        let (whiteResult, redResult) = try await (whiteMeasurement, redMeasurement)
        let whiteLuma = try #require(whiteResult)
        let redLuma = try #require(redResult)
        let whiteOK = abs(whiteLuma - 1.0) < 0.02
        let redOK = abs(redLuma - 0.2126) < 0.02
        #expect(whiteOK, "White luminance: \(whiteLuma)")
        #expect(redOK, "Red luminance: \(redLuma)")

        let darkTexture = try makeSolidTexture(harness: harness, width: 32, height: 32, rgba: (26, 26, 26, 255))
        let darkLuma = try #require(try await sensor.measureLuminance(of: darkTexture))
        let darkOK = darkLuma < 0.15
        #expect(darkOK)

        let greenImage = try makeSolidCGImage(width: 256, height: 128, rgba: (0, 255, 0, 255))
        let greenLuma = try #require(try await sensor.measureLuminance(of: greenImage))
        let greenOK = abs(greenLuma - 0.7152) < 0.02
        #expect(greenOK, "Green CGImage luminance: \(greenLuma)")
    }

    @Test("Metal 4 luma reduction preserves alpha-weighted EDR across partial groups and 6K frames")
    func weightedEDRLuma() async throws {
        let harness = try MetalOracleHarness()
        let sensor = try SurfaceLumaSensor(device: harness.device)
        let mixed = try harness.makeTexture(width: 3, height: 1, pixelFormat: .rgba16Float)
        let pixels: [SIMD4<Float16>] = [SIMD4(1, 0, 0, 1), SIMD4(0, 0.5, 0, 0.5), .zero]
        pixels.withUnsafeBytes { bytes in
            if let data = bytes.baseAddress {
                unsafe mixed.replace(region: MTLRegionMake2D(0, 0, 3, 1), mipmapLevel: 0, withBytes: data, bytesPerRow: bytes.count)
            }
        }
        let weighted = try #require(try await sensor.measureLuminance(of: mixed))
        let expectedWeighted = (0.2126 + 0.7152 * 0.5) / 1.5
        let weightedMatches = abs(weighted - expectedWeighted) < 1e-4
        #expect(weightedMatches)

        let transparent = try makeSolidTexture(harness: harness, width: 1, height: 1, rgba: (0, 0, 0, 0))
        #expect(try await sensor.measureLuminance(of: transparent) == nil)

        let width = 6016
        let height = 3384
        let frame = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, usage: .shaderRead)
        let rowsPerUpload = 64
        let bright = SIMD4<Float16>(4, 4, 4, 1)
        let rows = Array(repeating: bright, count: width * rowsPerUpload)
        rows.withUnsafeBytes { bytes in
            if let data = bytes.baseAddress {
                for y in stride(from: 0, to: height, by: rowsPerUpload) {
                    unsafe frame.replace(
                        region: MTLRegionMake2D(0, y, width, min(rowsPerUpload, height - y)),
                        mipmapLevel: 0,
                        withBytes: data,
                        bytesPerRow: width * MemoryLayout<SIMD4<Float16>>.stride,
                    )
                }
            }
        }
        let edr = try #require(try await sensor.measureLuminance(of: frame))
        let edrMatches = abs(edr - 4) < 1e-4
        #expect(edrMatches)
    }

    @Test("ComputeEffect encodings execute cleanly with persistent ComputeEffectSession on FrameRing")
    func liveComputeEffectEncodings() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device, depth: .double, label: "EffectsOracleTests.FrameRing")
        let session = ComputeEffectSession(device: harness.device)
        let src = try makeSolidTexture(harness: harness, width: 64, height: 64, rgba: (180, 120, 60, 255), pixelFormat: .rgba16Float)
        let dst = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba16Float)

        let slot = try await ring.acquireSlot()
        let submissionID = try ring.submit(slot, label: "EffectsOracleTests.ComputeSuite") { graph throws(MetalPipelineError) in
            try BlurEffect.dualKawase(radius: 8, passes: 2).encode(source: src, destination: dst, session: session, budget: .full, into: &graph)
            try BlurEffect.gaussian(radius: 4).encode(source: src, destination: dst, context: .idle, budget: .full, into: &graph)
            try LightingEffect.layerStylesSDF().encode(source: src, destination: dst, context: .idle, budget: .full, into: &graph)
            try FieldEffect.plasma().encode(source: src, destination: dst, context: .idle, budget: .full, into: &graph)
            try ParticleEffect.simulation(preset: .spark, particleCount: 64, colorMode: .ramp([.orange, .yellow])).encode(
                session: session,
                destination: dst,
                context: .idle,
                budget: .full,
                into: &graph,
            )
            _ = try FieldEffect.reactionDiffusion().encodeStep(
                session: session,
                width: 64,
                height: 64,
                context: .idle,
                budget: .full,
                into: &graph,
            )
        }
        let metrics = try await ring.awaitCompletion(submissionID)
        let noError = metrics.error == nil
        #expect(noError)
    }

    @Test("ShaderCatalog.allDescriptors matches allEntries and preserves dithersColor")
    func shaderCatalogDescriptorsPreserveDithersColor() {
        let descriptors = ShaderCatalog.allDescriptors()
        let countMatches = descriptors.count == ShaderCatalog.allEntries.count
        let themeIndex = ShaderCatalog.allEntries.firstIndex { entry in entry.name == "theme_backdrop" }
        let dithersPreserved = themeIndex.map { index in descriptors[index].shader.dithersColor } ?? false
        #expect(countMatches)
        #expect(dithersPreserved)
    }

    private func makeSolidCGImage(width: Int, height: Int, rgba: (UInt8, UInt8, UInt8, UInt8)) throws -> CGImage {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            unsafe CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            )
        )
        context.setFillColor(
            CGColor(
                srgbRed: CGFloat(rgba.0) / 255,
                green: CGFloat(rgba.1) / 255,
                blue: CGFloat(rgba.2) / 255,
                alpha: CGFloat(rgba.3) / 255,
            )
        )
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    private func makeSolidTexture(
        harness: MetalOracleHarness,
        width: Int,
        height: Int,
        rgba: (UInt8, UInt8, UInt8, UInt8),
        pixelFormat: MTLPixelFormat = .rgba8Unorm,
    ) throws -> any MTLTexture {
        let texture = try harness.makeTexture(width: width, height: height, pixelFormat: pixelFormat)
        let texelCount = width * height
        switch pixelFormat {
            case .rgba8Unorm:
                let bytesPerRow = width * 4
                let bytes: [UInt8] = (0..<texelCount).flatMap { _ in [rgba.0, rgba.1, rgba.2, rgba.3] }
                bytes.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
                    }
                }
            case .rgba16Float:
                let bytesPerRow = width * 8
                let pixel: [Float16] = [
                    Float16(Float(rgba.0) / 255.0),
                    Float16(Float(rgba.1) / 255.0),
                    Float16(Float(rgba.2) / 255.0),
                    Float16(Float(rgba.3) / 255.0),
                ]
                let channels: [Float16] = (0..<texelCount).flatMap { _ in pixel }
                channels.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
                    }
                }
            default:
                break
        }
        return texture
    }
}
