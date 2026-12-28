internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Fixtures
internal import Foundation
internal import ImagingLayout
internal import Interface
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import ShadingLayout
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
        let waves = WarpEffect.WaveEquation(waves: WarpEffect.Wave(count: .max), rate: 1).layout(at: 0).count
        expectNoDifference(EffectBudget(maxBlurTaps: .max).maxBlurTaps, 256)
        expectNoDifference(waves, 64)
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

    @Test(arguments: [Lightning(), MediaEffect.BlockGlitch(), MediaEffect.Flicker(), Lightning().limited(mix: 0.5)] as [any InlineSurfaceEffect]) func nothingFlashesForAPersonWhoAskedForNoFlashes(
        _ source: any InlineSurfaceEffect
    ) throws {
        let effect = EffectChain.buildExpression(source)
        let reduced = effect.withoutFlashes
        let steady = source.withoutFlashes
        #expect(effect.drivers.contains(.clock))
        #expect(!reduced.drivers.contains(.clock))
        expectNoDifference(reduced, EffectChain.buildExpression(steady))
        expectNoDifference(reduced.withoutFlashes, reduced)
        expectNoDifference(reduced.resolvedPasses(context: .idle, budget: .full).map(\.id), effect.resolvedPasses(context: .idle, budget: .full).map(\.id))
        let size = CGSize(width: 100, height: 100)
        let samples = [0, 0.1, 0.35].map { EffectContext(time: $0) }
        switch steady {
        case let glitch as MediaEffect.BlockGlitch:
            let periods = try samples.map { context in
                let draw = glitch.draw(in: size, context: context, budget: .full)
                try #require(draw.record.count >= MemoryLayout<Glitch>.size)
                return unsafe draw.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Glitch.self).blocks.seed.period }
            }
            #expect(periods.allSatisfy { $0 == periods.first })
        default:
            let shaders = try samples.map { context in try #require(steady.inlinePass(in: size, context: context, budget: .full).configuration?.shader) }
            #expect(shaders.allSatisfy { $0 == shaders.first })
        }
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
        expectKept(BlurEffect.Gaussian(), shader_field_blur.self)
        expectKept(BlurEffect.Backdrop(), shader_backdrop_blur.self)
        expectKept(OpticsEffect.VelocityMotionBlur(), shader_directional_blur.self)
        expectKept(LightingEffect.LayerStyles(stroke: .init(width: 4)), shader_layer_styles.self)
        expectKept(FinishingEffect.Deband(), Deband.self)
        expectKept(MediaEffect.BlockGlitch(), Glitch.self)
    }

    @Test(arguments: [(8, nil), (20, nil), (12, 4), (3, 9)] as [(CGFloat, CGFloat?)]) func aGaussianIsAsWideInAViewAsInATexture(_ radius: CGFloat, _ sigma: CGFloat?) {
        let budget = EffectBudget.full
        let blur = BlurEffect.Gaussian(radius: radius, sigma: sigma)
        let size = CGSize(width: 100, height: 100)
        let drawn = unsafe blur.draw(in: size, context: .idle, budget: budget).record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shader_field_blur.self) }
        let system: CGFloat? =
            switch blur.inlinePass(in: size, context: .idle, budget: budget) {
            case .gaussianBlur(let radius): radius
            case .color, .distortion, .layer, .unsupported: nil
            }
        let deviation = CGFloat(drawn.deviation * drawn.radius.value)
        expectNoDifference(system == nil, CGFloat(drawn.radius.value) < 2 * deviation)
        #expect(abs((system ?? deviation) - deviation) < 1e-4)
    }

    @Test func aBlurOfAViewReadsOneAxisAtATime() {
        func reaches(_ blur: some DrawnEffect) -> [CGSize] {
            blur.passes(context: .idle, budget: .full).compactMap { pass -> CGSize? in
                switch pass {
                case .inline(let make):
                    switch make(CGSize(width: 100, height: 100)) {
                    case .layer(_, let reach): reach
                    case .color, .distortion, .gaussianBlur, .unsupported: nil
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
            let clear = light.dashes.lazy.filter { dash in dash.start <= place && place <= dash.start + dash.length }.reduce(1) { clear, dash in clear * (1 - dash.opacity) }
            return abs((1 - clear) - strength)
        }
        #expect(shares.allSatisfy { error in error <= 0.8 / 64 + 1e-9 })
    }

    // --- [RIPPLES]

    @Test(arguments: [WarpEffect.Ripple.Style.water, .shockwave, .init(damping: 0)]) func aRippleEndsWhenItHasLeftTheView(_ style: WarpEffect.Ripple.Style) throws {
        let size = CGSize(width: 320, height: 200)
        let wave = WarpEffect.Ripple.Wave(style: style, origin: CGPoint(x: size.width / 2, y: size.height / 2), startTime: 2)
        let window = try #require(WarpEffect.Ripple(waves: [wave]).animationWindows(in: size, budget: .full)?.first)
        func strongest(after elapsed: Double) -> Double {
            let front = Double(style.speed) * elapsed
            let farthest = hypot(Double(size.width), Double(size.height)) / 2
            let behind = max(0, front - farthest)
            return Double(style.amplitude) * exp(-elapsed * style.damping - behind / Double(style.trail))
        }
        let duration: Double = window.upperBound - window.lowerBound
        expectNoDifference(window.lowerBound, wave.startTime)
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
            spotlight.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shader_spotlight.self).regions },
            merge.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shader_control_merge.self).regions },
            gradient.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shader_color_field.self).points }
        ]
        expectNoDifference(counts, [256, 256, 256])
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
        expectNoDifference(unsafe drawn.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Gain_decode.self).weight }, weight)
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
