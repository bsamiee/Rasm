internal import Algorithms
public import Color
public import CoreGraphics
public import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ColorFunction: String, CaseIterable, EffectFunction {
    case gamut = "gamut_grade"
    case cube = "cube_grade"
    case mixer = "color_mixer"
    case shape = "tone_shape"
    case curves = "rgb_curves"
    case tone = "tone_map"
    case clarity
    case blend = "solid_color"
    case gradient = "gradient_grade"
    case chromaKey = "chroma_key"
    case vignette
    case threshold = "threshold_matte"
    case contour = "contour_matte"

    var usage: Shader.UsageType { self == .clarity || self == .contour ? .layerEffect : .colorEffect }
}

public enum ColorGradeEffect: Sendable {
    public enum Transfer: CaseIterable, Sendable {
        case sRGB
        case linear
    }

    // --- [LIGHT]

    @MemberwiseInit(.public) public struct WideGamut: DrawnEffect {
        public var gain: SIMD3<Float> = .one
        public var gamma: CGFloat = 1
        public var gamutCompress: CGFloat = 0.25
        public var onset: CGFloat = 0.65

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            EffectDraw(ColorFunction.gamut, GamutGradeRecord(gain: SIMD4(gain, 1), gamma: held(gamma, 0.25...4), compression: held(gamutCompress, 0...1), onset: held(onset, 0...0.999)))
        }
    }

    @MemberwiseInit(.public) public struct ParametricCurves: DrawnEffect {
        public var shadowLift: CGFloat = 0
        public var midtoneGamma: CGFloat = 1
        public var highlightGain: CGFloat = 1
        public var preserveHue: CGFloat = 0.35

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = ToneShapeRecord(lift: Float(shadowLift), gamma: held(midtoneGamma, 0.25...4), gain: held(highlightGain, 0.25...3), hueKept: held(preserveHue, 0...1))
            return shadowLift == 0 && midtoneGamma == 1 && highlightGain == 1 ? .unchanged : EffectDraw(ColorFunction.shape, record)
        }
    }

    @MemberwiseInit(.public) public struct RGBCurves: DrawnEffect {
        public var red: [SIMD3<Float>] = []
        public var green: [SIMD3<Float>] = []
        public var blue: [SIMD3<Float>] = []
        public var master: [SIMD3<Float>] = []
        public var preserveHue: Float = 0

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let rows = [red, green, blue, master].map { points in
                let knots = points.filter { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }.uniqued(on: \.x).sorted { lhs, rhs in lhs.x < rhs.x }
                return [SIMD4(Float(knots.count), 0, 0, 0)] + knots.map { SIMD4($0, 0) }
            }
            let starts = SIMD4<UInt32>(rows.dropLast().reductions(0) { total, row in total + UInt32(row.count) })
            return EffectDraw(ColorFunction.curves, CurveGradeRecord(rows: starts, preserve: min(max(preserveHue, 0), 1)), payload: Data(elements: rows.flatMap(\.self)))
        }
    }

    @MemberwiseInit(.public) public struct Cube: DrawnEffect {
        public var cube: ColorCube
        public var space: CDLColorSpace = .signal

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let minimum = cube.minimum
            let maximum = cube.maximum
            let record = CubeGradeRecord(
                interpolation: cube.interpolation, size: UInt32(cube.size), domainMinimum: .init(x: minimum.x, y: minimum.y, z: minimum.z),
                domainMaximum: .init(x: maximum.x, y: maximum.y, z: maximum.z), space: space)
            return EffectDraw(ColorFunction.cube, record, payload: cube.bytes)
        }
    }

    @MemberwiseInit(.public) public struct ToneMap: DrawnEffect {
        public enum Curve: Equatable, Sendable {
            case aces
            case pbrNeutral
            case reinhard(preserveHue: Float = 0)
            case filmic(
                white: Float = 11.2, shoulderStrength: Float = 0.15, linearStrength: Float = 0.5, linearAngle: Float = 0.1, toeStrength: Float = 0.2, toeNumerator: Float = 0.02,
                toeDenominator: Float = 0.3, preserveHue: Float = 0, exposureEV: Float = 1)
            case bt2390(sourceNits: Float = 1_000, peakNits: Float = 203, whiteNits: Float = 203, black: Float = 0, knee: Float = 0.5)
        }

        public enum DynamicRange: Equatable, Sendable {
            case scene(Transfer)
            case display
        }

        public var curve: Curve = .aces
        public var exposureEV: CGFloat = 0
        public var mixAmount: CGFloat = 1
        public var input: DynamicRange = .display
        public var bias: Float = 0

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            switch input {
            case .scene(let transfer) where mixAmount > 0: drawn(linear: transfer == .linear)
            case .scene, .display: .unchanged
            }
        }

        private func drawn(linear: Bool) -> EffectDraw {
            let draw = { (kind: FormationCurve, payload: Data, gain: Float) in
                let record = ToneMapRecord(exposure: exp2(held(exposureEV, -24...24)) * gain, amount: held(mixAmount, 0...1), bias: bias * gain, curve: kind, linear: linear ? 1 : 0)
                return EffectDraw(ColorFunction.tone, record, payload: payload)
            }
            switch curve {
            case .aces: return draw(.aces, Data(), 1)
            case .pbrNeutral: return draw(.pbrNeutral, Data(), 1)
            case .reinhard(let hue): return draw(.reinhard, Data(elements: [ToneCurveParameters(preserveHue: min(max(hue, 0), 1))]), 1)
            case .filmic(let white, let shoulder, let linear, let angle, let toe, let numerator, let denominator, let hue, let stops):
                let parameters = HableToneCurveParameters(
                    statistic: .init(), toneCurve: .init(preserveHue: min(max(hue, 0), 1)), white: max(white, .leastNormalMagnitude), a: shoulder, b: linear, c: angle, d: max(toe, .ulpOfOne),
                    e: numerator, f: max(denominator, .ulpOfOne))
                return draw(.filmic, Data(elements: [parameters]), exp2(stops))
            case .bt2390(let source, let peak, let white, let black, let knee):
                let limits = DynamicRangeParameters(white: white, peak: peak)
                let parameters = EETFParameters(source: source, peak: peak, black: min(max(black, 0), 1), kneeOffset: knee, signal: limits)
                return source > 0 && peak > 0 && white > 0 ? draw(.bt2390, Data(elements: [parameters]), 1) : .unchanged
            }
        }
    }

    @MemberwiseInit(.public) public struct Clarity: DrawnEffect {
        public var radius: CGFloat = 8
        public var clarity: CGFloat = 0.4
        public var spatialSigma: Float = 0.55
        public var rangeSigmaStops: Float = 0.75
        public var shadows: ClosedRange<Float>? = -6 ... -2.5
        public var highlights: ClosedRange<Float>? = 0.5...3

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = ClarityRecord(
                tone: SIMD4(shadows?.lowerBound ?? -.infinity, shadows?.upperBound ?? -.infinity, highlights?.lowerBound ?? .infinity, highlights?.upperBound ?? .infinity),
                radius: radius.isFinite ? Float(max(0, radius)) : 0, amount: held(clarity, -1...2), spatialSigma: spatialSigma > .ulpOfOne ? spatialSigma : .ulpOfOne,
                rangeSigma: rangeSigmaStops > .ulpOfOne ? rangeSigmaStops : .ulpOfOne)
            return EffectDraw(ColorFunction.clarity, record, reach: .square(record.radius))
        }
    }

    // --- [COLOR]

    @MemberwiseInit(.public) public struct Mixer: DrawnEffect {
        public var targetHue: CGFloat = 0.6
        public var saturationShift: CGFloat = 0
        public var luminanceShift: CGFloat = 0
        public var tintColor: Color? = nil
        public var tintAmount: CGFloat = 0
        public var transfer: Transfer = .sRGB
        public var width: Angle = .degrees(90)
        public var softness: Angle = .degrees(90)
        public var chroma: ClosedRange<Float> = 0.005...0.2

        public var authoredColors: Set<Color> { .stated(tintColor) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = ColorMixerRecord(
                hue: Float(targetHue), saturation: held(saturationShift, -1...2), luminance: Float(luminanceShift), tint: tintColor == nil ? 0 : held(tintAmount, 0...1),
                width: Float(width.radians / (2 * .pi)), softness: Float(softness.radians / (2 * .pi)), chroma: SIMD2(chroma.lowerBound, chroma.upperBound), linear: transfer == .linear ? 1 : 0)
            let tint = tintColor.map(context.resolveRGBA) ?? .zero
            return saturationShift == 0 && luminanceShift == 0 && record.tint == 0 ? .unchanged : EffectDraw(ColorFunction.mixer, record, colors: [tint])
        }
    }

    public struct GradientMap: DrawnEffect {
        fileprivate static let heat: Self = {
            let colors: [SIMD3<Double>] = [SIMD3(0.05, 0.08, 0.35), SIMD3(0.10, 0.55, 0.78), SIMD3(0.95, 0.62, 0.12), SIMD3(1, 0.96, 0.85)]
            return Self(ColorGradient(colors: colors.map { color in PerceptualColor(gamut: .sRGB, encoded: color) }, interpolation: .oklab))
        }()

        private let stops: UInt32
        private let payload: Data
        public var mixAmount: CGFloat
        public var lightness: ClosedRange<Float>

        public init(_ gradient: ColorGradient, mixAmount: CGFloat = 1, lightness: ClosedRange<Float> = 0...1, maximumDeltaE: Double = PerceptualColor.jnd / 4) {
            let stops = gradient.approximated(in: .linear, maximumDeltaE: maximumDeltaE).stops
            self.stops = UInt32(stops.count)
            payload = Data(elements: stops.map { stop in stop.color.linearRGBA(.sRGB, premultiplied: true) }) + Data(elements: stops.map { stop in Float(stop.location) })
            self.mixAmount = mixAmount
            self.lightness = lightness
        }

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let span = lightness.upperBound - lightness.lowerBound
            let record = GradientGradeRecord(amount: held(mixAmount, 0...1), stops: stops, lightness: SIMD2(lightness.lowerBound, lightness.upperBound))
            return stops > 0 && mixAmount > 0 && span.isNormal && span > 0 ? EffectDraw(ColorFunction.gradient, record, payload: payload) : .unchanged
        }
    }

    @MemberwiseInit(.public) public struct Blend: DrawnEffect {
        public var color: Color? = nil
        public var opacity: CGFloat = 0.5
        public var mode: ShaderBlendMode = .normal
        public var seed: UInt32 = 1

        public var authoredColors: Set<Color> { .stated(color) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            EffectDraw(ColorFunction.blend, ColorBlendRecord(seed: seed, mode: mode), colors: [context.resolveColor(color, fallback: \.accent, opacity: min(max(opacity, 0), 1))])
        }
    }

    @MemberwiseInit(.public) public struct Vignette: DrawnEffect {
        public var strength: CGFloat = 0.45
        public var roundness: CGFloat = 1
        public var center: UnitPoint = .center
        public var reach: CGFloat = 2.2
        public var color: Color = .black
        public var highlights: CGFloat = 0

        public var authoredColors: Set<Color> { [color] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = VignetteRecord(
                center: SIMD2(Float(center.x), Float(center.y)), strength: held(strength, 0...1), roundness: held(roundness, 0.25...2), reach: Float(max(0, reach)), highlights: held(highlights, 0...1))
            return EffectDraw(ColorFunction.vignette, record, colors: [context.resolveRGBA(color)])
        }
    }

    // --- [MATTES]

    @MemberwiseInit(.public) public struct ChromaKey: DrawnEffect {
        public var keyColor: Color = Color(.sRGB, red: 0, green: 1, blue: 0)
        public var tolerance: CGFloat = 0.22
        public var softness: CGFloat = 0.12
        public var chroma: ClosedRange<Float> = 0.005...0.2
        public var spill: CGFloat = 0.5
        public var spillWidth: CGFloat = 0.08
        public var spillSoftness: CGFloat = 0.12

        public var authoredColors: Set<Color> { [keyColor] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = ChromaKeyRecord(
                tolerance: held(tolerance, 0...1), softness: held(softness, 0...1), chroma: SIMD2(chroma.lowerBound, chroma.upperBound), spill: held(spill, 0...1), spillWidth: held(spillWidth, 0...1),
                spillSoftness: held(spillSoftness, 0...1))
            return EffectDraw(ColorFunction.chromaKey, record, colors: [context.resolveRGBA(keyColor)])
        }
    }

    @MemberwiseInit(.public) public struct Threshold: DrawnEffect {
        public enum Mode: CaseIterable, Sendable {
            case threshold
            case edgeContour
        }

        public var mode: Mode = .threshold
        public var threshold: CGFloat = 0.5
        public var softness: CGFloat = 0.05
        public var foreground: Color? = nil
        public var background: Color? = nil
        public var contourRadius: CGFloat = 1

        public var authoredColors: Set<Color> { .stated(foreground, background) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let radius = mode == .edgeContour && Float(contourRadius).isFinite ? Float(max(0, contourRadius)) : 0
            let record = MatteRecord(threshold: held(threshold, 0...1), softness: held(softness, 0...1), hasBackground: background == nil ? 0 : 1, contourRadius: radius)
            return EffectDraw(
                mode == .threshold ? ColorFunction.threshold : .contour, record,
                colors: [context.resolveColor(foreground, fallback: \.primaryInk), context.resolveColor(background, fallback: \.canvas)], reach: .square(radius * Float(context.pixelLength)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ColorGradeEffect.GradientMap { public static var thermal: Self { .heat } }
extension SurfaceEffect where Self == ColorGradeEffect.Clarity { public static var clarity: Self { Self() } }
extension SurfaceEffect where Self == ColorGradeEffect.Vignette { public static var vignette: Self { Self() } }
extension SurfaceEffect where Self == ColorGradeEffect.ChromaKey { public static var chromaKey: Self { Self() } }
extension SurfaceEffect where Self == ColorGradeEffect.Threshold { public static var threshold: Self { Self() } }

extension CGFloat { fileprivate func held(_ range: ClosedRange<CGFloat>) -> Float { Float(Swift.min(Swift.max(self, range.lowerBound), range.upperBound)) } }
