internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import TestingSupport
internal import simd

@testable internal import Effects

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Effects Unit & Hardware Oracle Tests") struct EffectsOracleTests {
    @EffectChain private static func composedFour() -> EffectChain {
        SurfaceFinishEffect.foil(variant: .etched)
        SurfaceFinishEffect.glitter(density: 64)
        SurfaceFinishEffect.specularSweep(progress: 0.5)
        BlurEffect.backdrop(radius: 14)
    }

    @EffectChain private static func composedTwenty() -> EffectChain {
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
        BlurEffect.gaussian().spatial
        OpticsEffect.adaptiveSharpen()
        GlassEffect.enclosureBevel()
        LiquidDynamicsEffect.waterCaustics()
        WarpEffect.meshDeform()
        ColorGradeEffect.vignette()
        MediaEffect.grain()
        MediaEffect.dither()
        ParticleEffect.fluidDust()
    }

    @Test("EffectChain composes unbounded chains and flags without a 16-pass cap") func surfaceEffectBuilderComposition() {
        let empty = EffectChain.buildBlock()
        let emptyOK = empty.passes(context: .idle, budget: .full).isEmpty
        #expect(emptyOK)

        let four = Self.composedFour()
        #expect(four.drivers.contains(.clock))
        #expect(four.degradesOnReduceTransparency)
        let fourFull = four.passes(context: .idle, budget: .full).count == 4
        let fourMinimal = four.passes(context: .idle, budget: .minimal).isEmpty
        #expect(fourFull)
        #expect(fourMinimal)

        let optionalIncluded = EffectChain.buildOptional(EffectChain.buildExpression(WarpEffect.embossRelief()))
        let optionalSkipped = EffectChain.buildOptional(nil)
        let includedOK = optionalIncluded.passes(context: .idle, budget: .full).count == 1
        let skippedOK = optionalSkipped.passes(context: .idle, budget: .full).isEmpty
        #expect(includedOK)
        #expect(skippedOK)

        let twenty = Self.composedTwenty()
        let twentyOK = twenty.passes(context: .idle, budget: .full).count == 21
        #expect(twentyOK)
    }

    @Test("EffectBudget resolves thermal, low-power, renderActivity, and motionPolicy matrix") func effectBudgetMatrix() {
        let fullOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .nominal, lowPowerMode: false) == .full
        let fairOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .fair, lowPowerMode: false) == .balanced
        let lowPowerOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .nominal, lowPowerMode: true) == .balanced
        let throttledOK = EffectBudget.resolve(renderActivity: .throttled(hz: 30), motionPolicy: .system, thermalState: .nominal, lowPowerMode: false) == .balanced
        let pausedOK = EffectBudget.resolve(renderActivity: .paused, motionPolicy: .system, thermalState: .nominal, lowPowerMode: false) == .paused
        let reducedOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .reduced, thermalState: .nominal, lowPowerMode: false) == .reduced
        let seriousOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .serious, lowPowerMode: false) == .reduced
        let disabledOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .disabled, thermalState: .nominal, lowPowerMode: false) == .still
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

    @Test("GPUCircuitBreaker trips after 3 consecutive >8ms commits and resets on healthy commit") func circuitBreakerStateMachine() {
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

    @Test("LumaHysteresis enforces 0.4...0.6 deadband") func lumaHysteresisDeadband() {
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

    @Test("Metal 4 luma reduction preserves alpha-weighted EDR across partial groups and 6K frames", .metal4) func weightedEDRLuma() async throws {
        let harness = try MetalOracleHarness()
        let sensor = try SurfaceLumaSensor(device: harness.device)
        let pixels: [SIMD4<Float16>] = [SIMD4(1, 0, 0, 1), SIMD4(0, 0.5, 0, 0.5), .zero]
        let mixed = try harness.makeTexture(width: 3, height: 1, pixelFormat: .rgba16Float) { x, _ in pixels[x] }
        let weighted = try #require(try await sensor.measureLuminance(of: mixed))
        let expectedWeighted = (0.2126 + 0.7152 * 0.5) / 1.5
        let weightedMatches = abs(weighted - expectedWeighted) < 1e-4
        #expect(weightedMatches)

        let transparent = try harness.makeTexture(width: 1, height: 1) { _, _ in SIMD4<UInt8>(0, 0, 0, 0) }
        #expect(try await sensor.measureLuminance(of: transparent) == nil)

        let width = 6016
        let height = 3384
        let frame = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, usage: .shaderRead)
        let rowsPerUpload = 64
        let bright = SIMD4<Float16>(4, 4, 4, 1)
        let rows = Array(repeating: bright, count: width * rowsPerUpload)
        stride(from: 0, to: height, by: rowsPerUpload).forEach { y in MetalOracleHarness.upload(rows, to: frame, region: MTLRegionMake2D(0, y, width, min(rowsPerUpload, height - y))) }
        let edr = try #require(try await sensor.measureLuminance(of: frame))
        let edrMatches = abs(edr - 4) < 1e-4
        #expect(edrMatches)
    }

    private static func signedDistances(_ foreground: [Bool], width: Int) -> [Float] {
        let height = foreground.count / width
        return foreground.indices.map { index in
            let x = index % width
            let y = index / width
            let squaredDistances = foreground.indices.lazy.filter { foreground[$0] != foreground[index] }.map { other in
                let dx = x - other % width
                let dy = y - other / width
                return dx * dx + dy * dy
            }
            return (foreground[index] ? -1 : Float(1)) * Float(squaredDistances.min() ?? (width * width + height * height)).squareRoot()
        }
    }

    @Test(.metal4, arguments: [(1, 1, Int?.none), (1, 1, 0), (3, 2, 5), (5, 3, 11)], [MTLPixelFormat.r8Unorm, .rgba32Float]) func jumpFloodDistance(
        _ mask: (width: Int, height: Int, seed: Int?), _ format: MTLPixelFormat
    ) async throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let (width, height, seed) = mask
        let foreground = (0..<(width * height)).map { $0 == seed }
        let source =
            try format == .r8Unorm
            ? oracle.makeTexture(width: width, height: height, pixelFormat: format, usage: .shaderRead) { x, y in foreground[y * width + x] ? UInt8.max : 0 }
            : oracle.makeTexture(width: width, height: height, pixelFormat: format, usage: .shaderRead) { x, y in foreground[y * width + x] ? SIMD4<Float>(0, 0, 0, 1) : SIMD4<Float>(1, 0, 0, 0.5) }
        let output = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let ticket = try await ring.submit(label: #function) { graph throws(RenderingError) in
            try FieldImageEffect.signedDistance().encode(source: source, destination: output, context: .idle, budget: .full, session: ComputeEffectSession(device: oracle.device), into: &graph)
        }
        let feedback = try await ring.awaitCompletion(ticket)
        expectNoDifference(feedback.error, nil)
        let expected: [Float] = Self.signedDistances(foreground, width: width).flatMap { distance in [distance, max(0, distance), max(0, -distance), 1] }
        let result = MetalOracleHarness.compareFloat(MetalOracleHarness.readTexels(from: output, as: Float.self), expected: expected)
        #expect(result.isExactWithinTolerance, "\(result)")
    }

    @Test("The distance field of layer styles matches brute-force Euclidean distance for a concave mask with a hole", .metal4) func layerStylesDistance() async throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let (width, height) = (41, 27)
        let foreground = (0..<(width * height)).map { index in
            let (x, y) = (index % width, index / width)
            let body = (6..<29).contains(x) && (4..<22).contains(y)
            let notch = (21..<29).contains(x) && (14..<22).contains(y)
            let hole = (12..<16).contains(x) && (9..<13).contains(y)
            return body && !notch && !hole
        }
        let source = try oracle.makeTexture(width: width, height: height, usage: .shaderRead) { x, y in foreground[y * width + x] ? SIMD4<UInt8>(0, 0, 255, 255) : .zero }
        let field = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let offsets = try #require(oracle.device.makeBuffer(length: 4 * width * height, options: .storageModePrivate))
        let sites = try #require(oracle.device.makeBuffer(length: 8 * width * height, options: .storageModePrivate))
        let edges = EdtRecord(width: UInt32(width), height: UInt32(height), alphaThreshold: 0.5, invertMask: 0)

        let ticket = try await ring.submit(label: #function) { graph throws(RenderingError) in
            try EffectLibrary.encode(
                [
                    EffectLibrary.pass("edt_row_pass", textures: [source], buffers: [.value(edges), .buffer(offsets)], grid: .threads(MTLSize(width: height, height: 2, depth: 1))),
                    EffectLibrary.pass("edt_col_pass", textures: [field], buffers: [.value(edges), .buffer(offsets), .buffer(sites)], grid: .threads(MTLSize(width: width, height: 2, depth: 1)))
                ], into: &graph)
        }
        let completion = try await ring.awaitCompletion(ticket)
        expectNoDifference(completion.error, nil)

        let components = MetalOracleHarness.readTexels(from: field, as: Float.self)
        let values = foreground.indices.map { index in SIMD4(components[(index * 4)..<(index * 4 + 4)]) }
        let expected = Self.signedDistances(foreground, width: width).map { distance in distance - (distance < 0 ? -0.5 : 0.5) }
        let maximumError = zip(values, expected).map { actual, expected in abs(actual.x - expected) }.max() ?? .infinity
        #expect(maximumError < 1e-4)
        #expect(values.allSatisfy { sample in abs(hypot(sample.y, sample.z) - 1) < 1e-4 })
        let probes: [(x: Int, y: Int, normal: SIMD2<Float>)] = [(9, 2, SIMD2(0, -1)), (4, 7, SIMD2(-1, 0)), (12, 10, SIMD2(1, 0)), (6, 16, SIMD2(-1, 0)), (25, 12, SIMD2(0, 1))]
        probes.forEach { probe in
            let actual = values[probe.y * width + probe.x]
            #expect(simd_distance(SIMD2(actual.y, actual.z), probe.normal) < 1e-4, "Normal at (\(probe.x), \(probe.y))")
        }
    }
}
