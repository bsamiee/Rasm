import Appearance
import CoreGraphics
@testable import Effects
import Foundation
@unsafe @preconcurrency import Metal
import MetalPipeline
import Motion
import ShaderABI
import SwiftUI
import TestSupport
import Testing

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Effects Unit & Hardware Oracle Tests")
struct EffectsOracleTests {
    @Test("SurfaceEffectBuilder composes EmptyEffect, TupleEffect, and pass flags")
    func surfaceEffectBuilderComposition() {
        let empty = SurfaceEffectBuilder.buildBlock()
        let emptyPasses = empty.resolvedPasses(in: CGSize(width: 100, height: 100), context: .idle, budget: .full)
        #expect(emptyPasses.isEmpty)

        let tuple = SurfaceEffectBuilder.buildBlock(
            IridescentFoil(variant: .etched),
            MicroGlitter(density: 64),
            SpecularSweepGlare(progress: 0.5),
            BackdropBlur(radius: 14),
        )
        #expect(tuple.requiresClock)
        #expect(tuple.degradesOnReduceTransparency)

        let fullPasses = tuple.resolvedPasses(in: CGSize(width: 200, height: 120), context: .idle, budget: .full)
        let fullCountOK = fullPasses.count == 4
        #expect(fullCountOK)

        let minimalPasses = tuple.resolvedPasses(in: CGSize(width: 200, height: 120), context: .idle, budget: .minimal)
        #expect(minimalPasses.isEmpty)

        let optionalIncluded: OptionalEffect<EmbossRelief> = SurfaceEffectBuilder.buildOptional(EmbossRelief())
        let optionalSkipped: OptionalEffect<EmbossRelief> = SurfaceEffectBuilder.buildOptional(nil)
        let includedPasses = optionalIncluded.resolvedPasses(in: CGSize(width: 64, height: 64), context: .idle, budget: .full)
        let skippedPasses = optionalSkipped.resolvedPasses(in: CGSize(width: 64, height: 64), context: .idle, budget: .full)
        let includedOK = includedPasses.count == 1
        #expect(includedOK)
        #expect(skippedPasses.isEmpty)

        let wideTuple = SurfaceEffectBuilder.buildBlock(
            IridescentFoil(),
            MicroGlitter(),
            MetallicCoat(),
            SpecularSweepGlare(progress: 0.2),
            BacklitIconTile(),
            ParametricDisplacement(),
            ProjectionReproject(),
            CurvedEdgeScrollWarp(),
            PerceptualColorMixer(),
            ParametricCurvesAndLUTs(),
            SDFShapeComposer(),
        )
        let wideCountOK = wideTuple.resolvedPasses(in: CGSize(width: 200, height: 120), context: .idle, budget: .full).count == 11
        #expect(wideCountOK)
    }

    @Test("EffectTheme maps ThemeUniforms identically into rasm_theme_uniforms")
    func effectThemeParity() {
        let uniforms = Theme.default.uniforms(colorScheme: .dark, contrast: .increased, pixelLength: 0.5)
        let effectTheme = EffectTheme(uniforms: uniforms)
        let abi = effectTheme.abiUniforms
        let colorsMatch =
            abi.accent == uniforms.accent
            && abi.canvas == uniforms.canvas
            && abi.surface == uniforms.surface
            && abi.primary_ink == uniforms.primaryInk
        let metricsMatch =
            abi.corner_radius == uniforms.cornerRadius
            && abi.hairline_width == uniforms.hairlineWidth
            && abi.contrast_scale == 1.5
            && abi.pixel_scale == 2.0
        #expect(colorsMatch)
        #expect(metricsMatch)
    }

    @Test("EffectBudget resolves thermal, low-power, renderActivity, and motionPolicy matrix")
    func effectBudgetMatrix() {
        let fullOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .nominal, lowPowerMode: false) == .full
        let fairOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .fair, lowPowerMode: false) == .balanced
        let lowPowerOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .nominal, lowPowerMode: true) == .balanced
        let throttledOK = EffectBudget.resolve(renderActivity: .throttled(hz: 30), motionPolicy: .system, thermalState: .nominal, lowPowerMode: false) == .balanced
        let pausedOK = EffectBudget.resolve(renderActivity: .paused, motionPolicy: .system, thermalState: .nominal, lowPowerMode: false) == .paused
        let reducedPolicyOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .reduced, thermalState: .nominal, lowPowerMode: false) == .reduced
        let seriousThermalOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .serious, lowPowerMode: false) == .reduced
        let disabledPolicyOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .disabled, thermalState: .nominal, lowPowerMode: false) == .minimal
        let criticalThermalOK = EffectBudget.resolve(renderActivity: .active, motionPolicy: .system, thermalState: .critical, lowPowerMode: false) == .minimal
        let durationOK = EffectBudget.reduced.transitionDuration == MotionScale.reducedDuration
        #expect(fullOK)
        #expect(fairOK)
        #expect(lowPowerOK)
        #expect(throttledOK)
        #expect(pausedOK)
        #expect(reducedPolicyOK)
        #expect(seriousThermalOK)
        #expect(disabledPolicyOK)
        #expect(criticalThermalOK)
        #expect(!EffectBudget.minimal.permitsShaders)
        #expect(durationOK)
    }

    @Test("GPUCircuitBreaker trips after 3 consecutive >8ms commits and resets on healthy commit")
    func circuitBreakerStateMachine() {
        var breaker = GPUCircuitBreaker(frameBudgetSeconds: 0.008, tripConsecutiveOverruns: 3, cooldownFrames: 4)
        #expect(!breaker.isTripped)
        let firstAttempt = breaker.shouldAttemptFrame()
        #expect(firstAttempt)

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
        let halfOpenAttempt = breaker.shouldAttemptFrame()
        #expect(halfOpenAttempt)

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

    @Test("Tight algebraic maxSampleOffset bounds across ChromaticFringe, EmbossRelief, WaterCausticRefraction, and MultiWaveRipple")
    func sampleOffsetContracts() {
        let size = CGSize(width: 240, height: 160)
        let fringe = ChromaticFringe(separation: 10)
        let fringeOffset = fringe.layerShader(in: size, context: .idle, budget: .full).maxSampleOffset
        let fringeValid = abs(fringeOffset.width - 16.82) < 0.01
        #expect(fringeValid)

        let emboss = EmbossRelief(strength: 2.0)
        let embossOffset = emboss.layerShader(in: size, context: .idle, budget: .full).maxSampleOffset
        let embossValid = embossOffset == CGSize(width: 1, height: 1)
        #expect(embossValid)

        let caustics = WaterCausticRefraction(scale: 5, amplitude: 8)
        let causticOffset = caustics.layerShader(in: size, context: .idle, budget: .full).maxSampleOffset
        let causticValid = abs(causticOffset.width - 10.0) < 0.01
        #expect(causticValid)

        let manyWaves: [MultiWaveRipple.Wave] = (0..<12).map { index in
            let amp = CGFloat(index + 1)
            return MultiWaveRipple.Wave(amplitude: amp)
        }
        let ripple = MultiWaveRipple(waves: manyWaves)
        let rippleCountOK = ripple.waves.count == 8
        let rippleOffset = ripple.layerShader(in: size, context: .idle, budget: .full).maxSampleOffset
        let rippleOffsetOK = rippleOffset == CGSize(width: 8, height: 8)
        #expect(rippleCountOK)
        #expect(rippleOffsetOK)
    }

    @Test("SurfaceLumaSensor computes Rec.709 luminance on live Metal 4 GPU")
    func liveGPULumaSensor() throws {
        let sensor = try #require(SurfaceLumaSensor())
        let harness = try MetalOracleHarness()

        let whiteTexture = try makeSolidTexture(harness: harness, width: 32, height: 32, rgba: (255, 255, 255, 255))
        let whiteLuma = try #require(sensor.measureLuminance(of: whiteTexture))
        let whiteOK = abs(whiteLuma - 1.0) < 0.02
        #expect(whiteOK)

        let redTexture = try makeSolidTexture(harness: harness, width: 32, height: 32, rgba: (255, 0, 0, 255))
        let redLuma = try #require(sensor.measureLuminance(of: redTexture))
        let redOK = abs(redLuma - 0.2126) < 0.02
        #expect(redOK)

        let darkTexture = try makeSolidTexture(harness: harness, width: 32, height: 32, rgba: (26, 26, 26, 255))
        let darkLuma = try #require(sensor.measureLuminance(of: darkTexture))
        let darkOK = darkLuma < 0.15
        #expect(darkOK)
    }

    @Test("ComputeEffect encodings (DualKawasePyramid, Plasma, ReactionDiffusion, ParticleSimulation) execute cleanly on FrameRing")
    func liveComputeEffectEncodings() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device, depth: .double, label: "EffectsOracleTests.FrameRing")
        let src = try makeSolidTexture(harness: harness, width: 64, height: 64, rgba: (180, 120, 60, 255), pixelFormat: .rgba16Float)
        let dst = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rgba16Float)
        let rdSrc = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rg32Float)
        let rdDst = try harness.makeTexture(width: 64, height: 64, pixelFormat: .rg32Float)

        let slot = try await ring.acquireSlot()
        let submissionID = try ring.submit(slot, label: "EffectsOracleTests.ComputeSuite") { graph throws(MetalPipelineError) in
            try DualKawasePyramid(radius: 8).encode(source: src, destination: dst, context: .idle, budget: .full, into: &graph)
            try PlasmaAndVolumetricEnergy().encode(source: src, destination: dst, context: .idle, budget: .full, into: &graph)
            try ParticleSimulation(preset: .spark, particleCount: 64).encode(source: src, destination: dst, context: .idle, budget: .full, into: &graph)
            try ReactionDiffusionSim().encode(source: rdSrc, destination: rdDst, context: .idle, budget: .full, into: &graph)
        }
        let metrics = try await ring.awaitCompletion(submissionID)
        let noError = metrics.error == nil
        #expect(noError)
    }

    @Test("ShaderTransition exposes all 9 canonical GPU transitions")
    func shaderTransitionsComplete() {
        let transitions: [ShaderTransition] = [
            .liquidWipe(),
            .genie(),
            .crosswarp,
            .swirl(),
            .pixellate(),
            .radialSweep(),
            .windDissolve,
            .geometricGrid(),
            .fluidDust(),
        ]
        let countOK = transitions.count == 9
        let uniqueOK = Set(transitions.map { transition in String(describing: transition.kind) }).count == 9
        #expect(countOK)
        #expect(uniqueOK)
    }

    @Test("MetalSurfaceConfiguration equality compares presentation")
    func metalSurfaceConfigurationPresentationEquality() {
        let immediate = MetalSurfaceConfiguration(presentation: .immediate)
        let paced = MetalSurfaceConfiguration(presentation: .afterMinimumDuration(1.0 / 60.0))
        let pacedSame = MetalSurfaceConfiguration(presentation: .afterMinimumDuration(1.0 / 60.0))
        let notEqual = immediate != paced
        let equal = paced == pacedSame
        #expect(notEqual)
        #expect(equal)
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
