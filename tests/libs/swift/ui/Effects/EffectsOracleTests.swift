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

    @Test("Tight algebraic maxSampleOffset bounds across optics, caustics, emboss, and ripple") func sampleOffsetContracts() {
        let size = CGSize(width: 240, height: 160)
        switch OpticsEffect.chromaticFringe(separation: 10).inlinePass(in: size, context: .idle, budget: .full) {
        case .layer(_, let fringeOffset):
            let valid = fringeOffset == CGSize(width: 10, height: 10)
            #expect(valid)
        case .color, .distortion: Issue.record("Expected layer pass for chromaticFringe")
        }

        switch WarpEffect.embossRelief(strength: 2.0).inlinePass(in: size, context: .idle, budget: .full) {
        case .layer(_, let embossOffset):
            let valid = embossOffset == CGSize(width: 1, height: 1)
            #expect(valid)
        case .color, .distortion: Issue.record("Expected layer pass for embossRelief")
        }

        switch LiquidDynamicsEffect.waterCaustics(scale: 5, amplitude: 8).inlinePass(in: size, context: .idle, budget: .full) {
        case .layer(_, let causticOffset):
            let valid = abs(causticOffset.width - 323.2) < 0.1
            #expect(valid)
        case .color, .distortion: Issue.record("Expected layer pass for waterCaustics")
        }

        let waveIndices = Array(0..<12)
        let manyWaves = waveIndices.map { (index: Int) -> WarpEffect.RippleWave in
            let amp = CGFloat(index + 1)
            return WarpEffect.RippleWave(amplitude: amp)
        }
        switch WarpEffect.ripple(waves: manyWaves).inlinePass(in: size, context: .idle, budget: .full) {
        case .layer(_, let rippleOffset):
            let valid = rippleOffset == CGSize(width: 36, height: 36)
            #expect(valid)
        case .color, .distortion: Issue.record("Expected layer pass for ripple")
        }
    }

    @Test("SurfaceLumaSensor downsamples to maxAnalysisDimension and computes Rec.709 luminance on live Metal 4 GPU", .metal4) func liveGPULumaSensor() async throws {
        let maybeClamped = SurfaceLumaSensor.analysisDimensions(width: 6016, height: 3384, limit: 256)
        let clamped = try #require(maybeClamped)
        let clampedOK = clamped.width == 256 && clamped.height == 144
        #expect(clampedOK)

        let harness = try MetalOracleHarness()
        let sensor = try SurfaceLumaSensor(configuration: .init(maxAnalysisDimension: 128), device: harness.device)
        let limitOK = sensor.maxAnalysisDimension == 128
        #expect(limitOK)
        let defaultSensor = try SurfaceLumaSensor()
        let defaultLimitOK = defaultSensor.maxAnalysisDimension == SurfaceLumaSensor.Configuration.standard.maxAnalysisDimension
        #expect(defaultLimitOK)

        let whiteTexture = try harness.makeTexture(width: 32, height: 32) { _, _ in SIMD4<UInt8>(255, 255, 255, 255) }
        let redTexture = try harness.makeTexture(width: 32, height: 32) { _, _ in SIMD4<UInt8>(255, 0, 0, 255) }
        async let whiteMeasurement = sensor.measureLuminance(of: whiteTexture)
        async let redMeasurement = sensor.measureLuminance(of: redTexture)
        let (whiteResult, redResult) = try await (whiteMeasurement, redMeasurement)
        let whiteLuma = try #require(whiteResult)
        let redLuma = try #require(redResult)
        let whiteOK = abs(whiteLuma - 1.0) < 0.02
        let redOK = abs(redLuma - 0.2126) < 0.02
        #expect(whiteOK, "White luminance: \(whiteLuma)")
        #expect(redOK, "Red luminance: \(redLuma)")

        let darkTexture = try harness.makeTexture(width: 32, height: 32) { _, _ in SIMD4<UInt8>(26, 26, 26, 255) }
        let darkLuma = try #require(try await sensor.measureLuminance(of: darkTexture))
        let darkOK = darkLuma < 0.15
        #expect(darkOK)

        let greenImage = try OffscreenCanvas.makeSolidImage(OffscreenCanvas.Spec(width: 256, height: 128, gamut: .sRGB), red: 0, green: 1, blue: 0)
        let greenLuma = try #require(try await sensor.measureLuminance(of: greenImage))
        let greenOK = abs(greenLuma - 0.7152) < 0.02
        #expect(greenOK, "Green CGImage luminance: \(greenLuma)")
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

    @Test("ComputeEffect encodings execute cleanly with persistent ComputeEffectSession on FrameRing", .metal4) func liveComputeEffectEncodings() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device, depth: .double, label: "EffectsOracleTests.FrameRing")
        let session = ComputeEffectSession(device: harness.device)
        let src = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba16Float) { _, _ in SIMD4<Float16>(SIMD4<Float>(180, 120, 60, 255) / 255) }
        let dst = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba16Float)

        let submissionID = try await ring.submit(label: "EffectsOracleTests.ComputeSuite") { graph throws(RenderingError) in
            try BlurEffect.dualKawase(radius: 8, passes: 2).encode(source: src, destination: dst, session: session, budget: .full, into: &graph)
            try BlurEffect.gaussian(radius: 4).encode(source: src, destination: dst, context: .idle, budget: .full, into: &graph)
            try LightingEffect.layerStylesSDF().encode(source: src, destination: dst, context: .idle, budget: .full, into: &graph)
            try FieldEffect.plasma().encode(source: src, destination: dst, context: .idle, budget: .full, into: &graph)
            try ParticleEffect.simulation(preset: .spark, particleCount: 64, colorMode: .ramp([.orange, .yellow])).encode(
                session: session, destination: dst, context: .idle, budget: .full, into: &graph)
            _ = try FieldEffect.reactionDiffusion().encodeStep(session: session, width: 64, height: 64, context: .idle, budget: .full, into: &graph)
        }
        let metrics = try await ring.awaitCompletion(submissionID)
        let noError = metrics.error == nil
        #expect(noError)
    }

    @Test("The built-in shader catalog preserves names and dithering") func shaderCatalogDescriptorsPreserveDithersColor() {
        let descriptors = EffectShaderID.allCases.map(\.zeroed)
        let countMatches = Set(descriptors.map(\.function.name)).count == EffectShaderID.allCases.count
        let dithersPreserved = descriptors.first { shader in shader.function.name == "theme_backdrop" }?.dithersColor == true
        #expect(countMatches)
        #expect(dithersPreserved)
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
            try FieldImageEffect.signedDistance().encode(source: source, destination: output, context: .idle, budget: .full, into: &graph)
        }
        let feedback = try await ring.awaitCompletion(ticket)
        expectNoDifference(feedback.error, nil)
        let expected: [Float] = Self.signedDistances(foreground, width: width).flatMap { distance in [distance, max(0, distance), max(0, -distance), 1] }
        let result = MetalOracleHarness.compareFloat(MetalOracleHarness.readTexels(from: output, as: Float.self), expected: expected)
        #expect(result.isExactWithinTolerance, "\(result)")
    }

    @Test("LayerEffects EDT matches brute-force Euclidean distance for a concave mask with a hole", .metal4) func layerEffectsSignedDistanceMatchesBruteForceForConcaveMaskWithHole() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device, bundle: EffectLibrary.bundle)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let width = 41
        let height = 27
        let foreground = (0..<(width * height)).map { index in
            let x = index % width
            let y = index / width
            let body = (6..<29).contains(x) && (4..<22).contains(y)
            let notch = (21..<29).contains(x) && (14..<22).contains(y)
            let hole = (12..<16).contains(x) && (9..<13).contains(y)
            return body && !notch && !hole
        }
        let source = try oracle.makeTexture(width: width, height: height, usage: .shaderRead) { x, y in foreground[y * width + x] ? SIMD4<UInt8>(0, 0, 255, 255) : .zero }
        let horizontal = try oracle.makeTexture(width: width, height: height, pixelFormat: .rg32Float, usage: [.shaderRead, .shaderWrite])
        let field = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let output = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.shaderRead, .shaderWrite])
        let overflow = try #require(oracle.device.makeBuffer(length: 16, options: .storageModePrivate))

        let rowPipeline = try await pipelineLibrary.computePipeline(functionName: "edt_row_pass")
        let colPipeline = try await pipelineLibrary.computePipeline(functionName: "edt_col_pass")
        let compositePipeline = try await pipelineLibrary.computePipeline(functionName: "layer_effects_composite")
        let edtUniforms = EdtUniforms(width: UInt32(width), height: UInt32(height), alphaThreshold: 0.5, invertMask: 0)
        let layerUniforms = LayerEffectUniforms(
            dropShadowColor: .zero, innerShadowColor: .zero, outerGlowColor: .zero, innerGlowColor: .zero, strokeColor: SIMD4<Float>(1, 0, 0, 1), bevelHighlightColor: .zero, bevelShadowColor: .zero,
            dropShadowOffset: .zero, innerShadowOffset: .zero, dropShadowRadius: 0, innerShadowRadius: 0, outerGlowRadius: 0, innerGlowRadius: 0, strokeWidth: 4, bevelDepth: 0,
            strokePosition: .outside, flags: LayerEffectFlags(rawValue: 1 << 4))

        let ticket = try await ring.submit(label: "LayerEffectsEDT") { graph throws(RenderingError) in
            let edtSlice = try graph.scratch.allocate(edtUniforms)
            let layerSlice = try graph.scratch.allocate(layerUniforms)

            let rowTable = try graph.argumentTable(buffers: [.address(edtSlice.gpuAddress), .buffer(overflow)], textures: [horizontal, source])
            let colTable = try graph.argumentTable(buffers: [.address(edtSlice.gpuAddress), .buffer(overflow)], textures: [field, horizontal])
            let compositeTable = try graph.argumentTable(buffers: [.address(layerSlice.gpuAddress)], textures: [output, source, field])

            let tgBytes = ((2 * max(width, height) * 4 + 15) / 16) * 16
            try graph.computePass(label: "LayerEffectsEDT") { pass in
                pass.setComputePipelineState(rowPipeline)
                pass.setArgumentTable(rowTable)
                pass.setThreadgroupMemoryLength(tgBytes, atIndex: 0)
                pass.dispatchThreadgroups(MTLSize(width: height, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)

                pass.setComputePipelineState(colPipeline)
                pass.setArgumentTable(colTable)
                pass.setThreadgroupMemoryLength(tgBytes, atIndex: 0)
                pass.dispatchThreadgroups(MTLSize(width: width, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)

                pass.setComputePipelineState(compositePipeline)
                pass.setArgumentTable(compositeTable)
                pass.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            }
        }
        let edtMetrics = try await ring.awaitCompletion(ticket)
        expectNoDifference(edtMetrics.error, nil)
        let edtTexels = MetalOracleHarness.readTexels(from: output)
        let fieldComponents = MetalOracleHarness.readTexels(from: field, as: Float.self)
        let fieldValues = foreground.indices.map { index in SIMD4(fieldComponents[(index * 4)..<(index * 4 + 4)]) }
        let expectedDistances = Self.signedDistances(foreground, width: width)
        let maximumError = zip(fieldValues, expectedDistances).map { actual, expected in abs(actual.x - expected) }.max() ?? .infinity
        let tolerance: Float = 1e-4
        let withinDistanceTolerance = maximumError < tolerance
        #expect(withinDistanceTolerance, "Every pixel must agree with the signed brute-force Euclidean distance")
        #expect(fieldValues.allSatisfy { sample in abs(hypot(sample.y, sample.z) - 1) < tolerance })
        let normalProbes: [(x: Int, y: Int, expected: SIMD2<Float>)] = [(9, 2, SIMD2(0, -1)), (4, 7, SIMD2(-1, 0)), (12, 10, SIMD2(1, 0)), (6, 16, SIMD2(-1, 0)), (25, 12, SIMD2(0, 1))]
        normalProbes.forEach { probe in
            let actual = fieldValues[probe.y * width + probe.x]
            let normalWithinTolerance = simd_distance(SIMD2(actual.y, actual.z), probe.expected) < tolerance
            #expect(normalWithinTolerance, "Normal at (\(probe.x), \(probe.y))")
        }
        let outsideStrokeIdx = (2 * width + 9) * 4
        let holeStrokeIdx = (10 * width + 12) * 4
        let farOutsideIdx = (0 * width + 40) * 4
        let deepInteriorIdx = (7 * width + 9) * 4
        expectNoDifference(Array(edtTexels[outsideStrokeIdx..<(outsideStrokeIdx + 4)]), [255, 0, 0, 255])
        expectNoDifference(Array(edtTexels[holeStrokeIdx..<(holeStrokeIdx + 4)]), [255, 0, 0, 255])
        expectNoDifference(Array(edtTexels[farOutsideIdx..<(farOutsideIdx + 4)]), [0, 0, 0, 0])
        expectNoDifference(Array(edtTexels[deepInteriorIdx..<(deepInteriorIdx + 4)]), [0, 0, 255, 255])
    }
}
