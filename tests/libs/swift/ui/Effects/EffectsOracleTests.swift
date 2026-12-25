internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Fixtures
internal import Foundation
internal import ImagingLayout
internal import Interface
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectsOracleTests {

    // --- [CHAINS]

    @EffectChain private static func layeredBackdrop(withRelief: Bool) -> EffectChain {
        EffectChain(BlurEffect.Backdrop(radius: 14), id: "background")
        withRelief ? EffectChain.buildExpression(WarpEffect.Emboss()) : EffectChain.buildBlock()
        EffectChain(BlurEffect.Backdrop(radius: 14), id: "foreground")
    }

    @Test func surfaceEffectsKeepTheirIdentityWhenTheMiddleLayerOrTransparencyChanges() {
        let withoutRelief = Self.layeredBackdrop(withRelief: false)
        let withRelief = Self.layeredBackdrop(withRelief: true)
        let backdrops = withoutRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let layers = withRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let opaque = withRelief.resolvedPasses(context: EffectContext(reduceTransparency: true), budget: .full).map(\.id)

        expectNoDifference(Set(backdrops).count, 2)
        expectNoDifference(layers.filter { backdrops.contains($0) }, backdrops)
        expectNoDifference(opaque, layers)
    }

    // --- [BUDGETS]

    @Test(arguments: [(24, Float(24)), (120, 60)]) func resolvedBudgetCapsSurfaceCadence(_ requested: Int, _ expected: Float) {
        let budget = EffectBudget.resolve(activity: .throttled(hz: requested))
        let surface = MetalSurfaceConfiguration(preferredFrameRateRange: CAFrameRateRange(minimum: 90, maximum: 120, preferred: 120))
        let cadence = surface.resolvedFrameRateRange(renderActivity: .active, budget: budget)
        expectNoDifference(cadence.minimum, expected)
        expectNoDifference(cadence.maximum, expected)
        expectNoDifference(cadence.preferred, expected)
    }

    @Test func burstRespectsMotionAndThermalLimits() {
        let burst = CelebrationBurst(startTime: 0)
        let reduced = EffectBudget.resolve(motionPolicy: .reduced)
        let disabled = EffectBudget.resolve(motionPolicy: .disabled)
        let critical = EffectBudget.resolve(motionPolicy: .disabled, load: .critical)
        expectNoDifference(burst.passes(context: .idle, budget: .full).count, 1)
        expectNoDifference(burst.passes(context: .idle, budget: reduced).count, 0)
        expectNoDifference(burst.passes(context: .idle, budget: disabled).count, 0)
        #expect(!critical.permitsShaders)
    }

    @Test func aCountOfACallerStaysWithinOneFrame() throws {
        let wave = WarpEffect.WaveEquation(waves: WarpEffect.Wave(count: .max), rate: 1).draw(in: CGSize(width: 100, height: 100), context: .idle, budget: .full)
        let waves = unsafe wave.record.suffix(MemoryLayout<WaveParameters>.size).withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: WaveParameters.self).count }
        let studio = unsafe MaterialLighting(samples: .max).studio(in: .idle).withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: FinishStudioRecord.self).samples }
        expectNoDifference(EffectBudget(maxBlurTaps: .max).maxBlurTaps, 256)
        expectNoDifference(waves, 64)
        expectNoDifference(studio, 256)
        #expect(throws: RenderingError.unmet(.capacity(255, limit: 64))) { try FinishingEffect.Stipple(dotCount: 10, radius: 1...2, rounds: 255, ink: .black, paper: .white).validate() }
    }

    @Test(arguments: [(256, 256), (1_920, 1_080), (3_840, 2_160), (16_384, 16_384)]) func aSolverStaysWithinOneShortCommand(_ width: Int, _ height: Int) {
        let sweeps = FieldSimulation.mostSweeps(width: width, height: height)
        #expect((1...256).contains(sweeps))
        #expect(sweeps == 1 || sweeps * width * height <= 1 << 29)
    }

    @Test(arguments: [(1, 1.0 / 60, 13), (400, 1.0 / 60, 5_143), (1, 0, 0)] as [(Float, Float, Int)]) func aFastWaveTakesTheStepsItsSpeedNeeds(_ speed: Float, _ deltaTime: Float, _ steps: Int) {
        expectNoDifference(FieldSimulation.Wave(speed: speed).pace(over: 540, deltaTime: deltaTime).steps, steps)
    }

    @Test(arguments: [EffectChain.buildExpression(Lightning()), .buildExpression(MediaEffect.BlockGlitch()), .buildExpression(MediaEffect.Damage()), .buildExpression(Lightning().limited(mix: 0.5))])
    func nothingFlashesForAPersonWhoAskedForNoFlashes(_ effect: EffectChain) {
        #expect(effect.withoutFlashes != effect)
        expectNoDifference(effect.withoutFlashes.withoutFlashes, effect.withoutFlashes)
        expectNoDifference(effect.withoutFlashes.resolvedPasses(context: .idle, budget: .full).map(\.id), effect.resolvedPasses(context: .idle, budget: .full).map(\.id))
        let bolt = Lightning().withoutFlashes
        let records = [0, 0.1, 0.35].map { time in bolt.draw(in: CGSize(width: 100, height: 100), context: EffectContext(time: time), budget: .full).record }
        #expect(records.allSatisfy { record in record == records[0] })
    }

    // --- [BLURS]

    @Test func anEffectKeepsItsLengthsOnBattery() {
        func expectKept<Record: BitwiseCopyable>(_ effect: some DrawnEffect, _: Record.Type, _ location: SourceLocation = #Testing::sourceLocation) {
            let records = [1, 0.5].map { share in
                let drawn = effect.draw(in: CGSize(width: 100, height: 100), context: .idle, budget: EffectBudget(sampleScale: share))
                return String(customDumping: unsafe drawn.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) })
            }
            #expect(records[0] == records[1], sourceLocation: location)
        }
        expectKept(BlurEffect.Gaussian(), GaussianBlurRecord.self)
        expectKept(BlurEffect.Backdrop(), BackdropBlurRecord.self)
        expectKept(OpticsEffect.VelocityMotionBlur(), MotionBlurRecord.self)
        expectKept(LightingEffect.LayerStyles(stroke: .init(width: 4)), LayerStylesRecord.self)
        expectKept(FinishingEffect.Deband(), DebandRecord.self)
        expectKept(MediaEffect.BlockGlitch(), BlockGlitchRecord.self)
    }

    @Test(arguments: [(8, nil), (20, nil), (12, 4), (3, 9)] as [(CGFloat, CGFloat?)]) func aGaussianIsAsWideInAViewAsInATexture(_ radius: CGFloat, _ sigma: CGFloat?) {
        let budget = EffectBudget.full
        let blur = BlurEffect.Gaussian(radius: radius, sigma: sigma)
        let size = CGSize(width: 100, height: 100)
        let drawn = unsafe blur.draw(in: size, context: .idle, budget: budget).record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: GaussianBlurRecord.self) }
        let system: CGFloat? =
            switch blur.inlinePass(in: size, context: .idle, budget: budget) {
            case .gaussianBlur(let radius): radius
            case .color, .distortion, .layer: nil
            }
        expectNoDifference(system, drawn.radius < 2 * drawn.sigma ? nil : CGFloat(drawn.sigma))
    }

    @Test func aBlurOfAViewReadsOneAxisAtATime() {
        func reaches(_ blur: some DrawnEffect) -> [CGSize] {
            blur.passes(context: .idle, budget: .full).compactMap { pass -> CGSize? in
                switch pass {
                case .inline(let make):
                    switch make(CGSize(width: 100, height: 100)) {
                    case .layer(_, let reach): reach
                    case .color, .distortion, .gaussianBlur: nil
                    }
                case .surface: nil
                }
            }
        }
        let axes = [CGSize(width: 12, height: 0), CGSize(width: 0, height: 12)]
        expectNoDifference(reaches(BlurEffect.Gaussian(radius: 12, edge: .normalize)), axes)
        expectNoDifference(reaches(BlurEffect.Progressive(radius: 12)), axes)
        expectNoDifference(reaches(BlurEffect.Progressive(radius: Varying(12, follows: .highlights))), [CGSize(width: 12, height: 12)])
        expectNoDifference(BlurEffect.Progressive(radius: 12).limited(mix: 0.5).passes(context: .idle, budget: .full).count, 1)
    }

    @Test func theBandsOfAnOutlineLightAddUpToItsBeam() {
        let light = OutlineLight(beam: [.init(location: 0.1, strength: 0), .init(location: 0.5, strength: 0.8), .init(location: 0.6, strength: 0)], bands: 64)
        let shares = [(0.05, 0), (0.3, 0.4), (0.5, 0.8), (0.55, 0.4), (0.9, 0)].map { place, strength in
            let clear = light.dashes.filter { dash in dash.start <= place && place <= dash.start + dash.length }.reduce(1) { clear, dash in clear * (1 - dash.opacity) }
            return abs((1 - clear) - strength)
        }
        #expect(shares.allSatisfy { error in error <= 0.8 / 64 + 1e-9 })
    }

    // --- [RIPPLES]

    @Test(arguments: [WarpEffect.Ripple.Style.water, .shockwave, .init(damping: 0)]) func aRippleEndsWhenItHasLeftTheView(_ style: WarpEffect.Ripple.Style) throws {
        let size = CGSize(width: 320, height: 200)
        let wave = WarpEffect.Ripple.Wave(style: style, origin: CGPoint(x: 160, y: 100), startTime: 2)
        let window = try #require(WarpEffect.Ripple(waves: [wave]).animationWindows(in: size, budget: .full)?.first)
        func strongest(after elapsed: Double) -> Double {
            let radii = stride(from: 0, through: hypot(160, 100), by: 0.5).filter { radius in radius <= Double(style.speed) * elapsed }
            let heights = radii.map { radius in exp(-(Double(style.speed) * elapsed - radius) / Double(style.trail)) }
            return Double(style.amplitude) * exp(-elapsed * style.damping) * (heights.max() ?? 0)
        }
        let duration: Double = window.upperBound - window.lowerBound
        expectNoDifference(window.lowerBound, 2)
        #expect(strongest(after: duration - 0.1) > Double(style.threshold))
        #expect(strongest(after: duration + 0.1) < Double(style.threshold))
    }

    @Test(arguments: [WarpEffect.Ripple.Style(wavelength: 0), .init(threshold: 0), .init(wavelength: -4, trail: 0, threshold: -1)]) func aRippleOfNoLengthOrLimitStillEndsAndDraws(
        _ style: WarpEffect.Ripple.Style
    ) throws {
        let wave = WarpEffect.Ripple.Wave(style: style, origin: CGPoint(x: 160, y: 100))
        let window = try #require(wave.lifetime(in: CGSize(width: 320, height: 200)))
        let record = wave.record(at: 0.1)
        #expect(window.upperBound < 60)
        #expect(record.frequency.isFinite && record.amplitude.isFinite)
    }

    // --- [REGIONS]

    @Test func aPixelReadsNoMoreRegionsOrPointsThanTheScreenHasTimeFor() {
        let regions = (0..<5000).map { index in SurfaceRegion(CGRect(x: 10 * index, y: 0, width: 8, height: 8), radius: 2) }
        let size = CGSize(width: 100, height: 100)
        let spotlight = InterfaceEffect.Spotlight(regions: regions).draw(in: size, context: .idle, budget: .full)
        let merge = InterfaceEffect.MergedContent(regions: regions).draw(in: size, context: .idle, budget: .full)
        let gradient = PointGradient(points: regions.map { _ in .init(position: .zero, color: .red) }).draw(in: size, context: .idle, budget: .full)
        let counts = unsafe [
            spotlight.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: SpotlightRecord.self).regions },
            merge.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: ControlMergeRecord.self).regions },
            gradient.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: ColorFieldRecord.self).points }
        ]
        expectNoDifference(counts, [1024, 1024, 64])
    }

    // --- [LUMINANCE]

    @Test func theLuminanceOfAnImageIsReadInLinearLightWhereItCovers() async throws {
        let picture = try CGImage.drawn(width: 4, height: 3) { context in
            context.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 3))
        }
        let measured = try #require(try await SurfaceLumaSensor.measureLuminance(of: picture))
        let clear = try await SurfaceLumaSensor.measureLuminance(of: .drawn(width: 2, height: 2))
        #expect(abs(measured - pow((0.5 + 0.055) / 1.055, 2.4)) < 0.005)
        expectNoDifference(clear, nil)
    }

    @Test(arguments: [ColorScheme.light, .dark]) @MainActor func aSurfaceGetsItsColorsInOrderAsItsViewShowsThem(_ scheme: ColorScheme) {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let context = EffectContext(environment: environment, colors: [.primary, .white, .primary])
        expectNoDifference(context.colors[0], context.colors[2])
        #expect((context.colors[0].x < context.colors[1].x) == (scheme == .light))
    }

    @Test func aColorReachesAnHDRVideoSurfaceInItsPrimaries() {
        let red = EffectContext.convertLinearDisplayP3(SIMD4(1, 0, 0, 1), to: .extendedLinearBT2020)
        #expect(simd_distance(red, SIMD4(0.753833, 0.045744, -0.001210, 1)) < 0.0005)
    }

    @Test(arguments: [(1, 0), (2, 0.5), (4, 1), (16, 1)] as [(Float, Float)]) func aGainMapFollowsWhatTheDisplayCanShowNow(_ headroom: Float, _ weight: Float) throws {
        let map = FinishingEffect.GainMap(image: Image(systemName: "sun.max"), minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4)
        let drawn = map.draw(in: CGSize(width: 100, height: 100), context: EffectContext(headroom: headroom), budget: .full)
        expectNoDifference(unsafe drawn.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: GainMapRecord.self).weight }, weight)
    }

    @Test func lumaHysteresisDeadband() {
        var hysteresis = LumaHysteresis(initial: .dark)
        #expect(hysteresis.update(luminance: 0.55) == .dark)
        #expect(hysteresis.update(luminance: 0.60) == .light)
        #expect(hysteresis.update(luminance: 0.45) == .light)
        #expect(hysteresis.update(luminance: 0.40) == .dark)
        #expect(hysteresis.update(luminance: .nan) == .dark)
    }
}
