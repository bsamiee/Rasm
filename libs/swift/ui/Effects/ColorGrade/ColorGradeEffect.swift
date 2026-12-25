internal import Algorithms
public import Color
public import CoreGraphics
public import EffectsLayout
internal import Foundation
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ColorFunction: String, CaseIterable, EffectFunction {
    case tone = "nearby_tone"
    case edges = "edge_matte"

    var usage: Shader.UsageType { .layerEffect }
}

public enum ColorGradeEffect: Sendable {
    public enum Transfer: CaseIterable, Sendable {
        case sRGB
        case linear

        fileprivate var space: ColorWorkingSpace {
            switch self {
            case .sRGB: .linear
            case .linear: .scene
            }
        }
    }

    // --- [LIGHT]

    @MemberwiseInit(.public) public struct WideGamut: ColorEffect {
        public var gain: SIMD3<Float> = .one
        public var gamma: CGFloat = 1
        public var gamutCompress: CGFloat = 0.25
        public var onset: CGFloat = 0.65

        public func drawing(in _: CGSize, context _: EffectContext) -> ColorDrawing {
            let primary = PrimaryColorParameters(gain: gain, gamma: held(gamma, 0.25...4))
            let share = held(gamutCompress, 0...1)
            let threshold = 1 + (held(onset, 0...0.999) - 1) * share
            let limits = GamutCompressionParameters(threshold: .init(repeating: threshold), scale: .init(repeating: 1 - threshold), power: 1, inverted: 0)
            return share > 0
                ? ColorDrawing("primary_gamut_compression", in: .linear, steps: [.init(primary), .init(limits)]) : ColorDrawing(PrimaryColorParameters.function, in: .linear, steps: [.init(primary)])
        }
    }

    @MemberwiseInit(.public) public struct ParametricCurves: ColorEffect {
        public var shadowLift: CGFloat = 0
        public var midtoneGamma: CGFloat = 1
        public var highlightGain: CGFloat = 1
        public var preserveHue: CGFloat = 0.35
        public var saturation: Float = 1
        public var vibrance: Float = 0

        public func drawing(in _: CGSize, context _: EffectContext) -> ColorDrawing {
            var record = PrimaryColorParameters(gain: SIMD3(repeating: held(highlightGain, 0.25...3)), gamma: held(midtoneGamma, 0.25...4))
            record.lift = .init(repeating: Float(shadowLift))
            record.preserveHue = held(preserveHue, 0...1)
            record.saturation = min(max(saturation, 0), 4)
            record.vibrance = min(max(vibrance, -1), 1)
            let changes = shadowLift != 0 || midtoneGamma != 1 || highlightGain != 1 || record.saturation != 1 || record.vibrance != 0
            return changes ? ColorDrawing(PrimaryColorParameters.function, in: .linear, steps: [.init(record)]) : .unchanged
        }
    }

    @MemberwiseInit(.public) public struct RGBCurves: ColorEffect {
        public var red: [SIMD3<Float>] = []
        public var green: [SIMD3<Float>] = []
        public var blue: [SIMD3<Float>] = []
        public var master: [SIMD3<Float>] = []
        public var preserveHue: Float = 0

        public func drawing(in _: CGSize, context _: EffectContext) -> ColorDrawing {
            let rows = [red, green, blue, master].map { points in
                let knots = points.filter { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }.uniqued(on: \.x).sorted { lhs, rhs in lhs.x < rhs.x }
                return [SIMD4(Float(knots.count), 0, 0, 0)] + knots.map { SIMD4($0, 0) }
            }
            let record = RGBCurveParameters(curves: .init(), style: .stated(.video, saturationScale: 1), preserveHue: min(max(preserveHue, 0), 1))
            let table = ColorDrawing.Table(rows)
            return ColorDrawing(
                "rgb_curve", in: .linear, steps: [.init(record, tables: [table]) { device throws(RenderingError) in .rgbCurve(record, curves: try EffectLibrary.table(table, on: device)) }])
        }
    }

    @MemberwiseInit(.public) public struct Cube: ColorEffect {
        public var cube: ColorCube
        public var space: ColorWorkingSpace = .signal
        public var keptTone: Float = 0
        public var keptColor: Float = 0
        public var extended: Bool = false

        public func drawing(in _: CGSize, context _: EffectContext) -> ColorDrawing {
            let (minimum, maximum) = (cube.minimum, cube.maximum)
            let (tone, color, extended, cube) = (min(max(keptTone, 0), 1), min(max(keptColor, 0), 1), extended, cube)
            let record = CubeLUTParameters(
                interpolation: cube.interpolation, size: UInt32(cube.size), domainMinimum: .init(x: minimum.x, y: minimum.y, z: minimum.z),
                domainMaximum: .init(x: maximum.x, y: maximum.y, z: maximum.z), lattice: .init(), volume: .init(), keptTone: tone, keptColor: color, extended: extended ? 1 : 0, reserved: 0)
            let table = ColorDrawing.Table(texels: cube.bytes, width: cube.size * cube.size, height: cube.size)
            return ColorDrawing(
                "cube", in: space,
                steps: [
                    .init(record, tables: [table]) { device throws(RenderingError) in try .cube(ImageCubeLUT(cube, on: device), keepingTone: tone, color: color, extended: extended) }
                ])
        }
    }

    @MemberwiseInit(.public) public struct ToneMap: ColorEffect {
        public enum Curve: Equatable, Sendable {
            case aces(preserveHue: Float = 0)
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

        public var curve: Curve = .aces()
        public var exposureEV: CGFloat = 0
        public var mixAmount: CGFloat = 1
        public var input: DynamicRange = .display
        public var bias: Float = 0
        public var inverted: Bool = false

        public func drawing(in _: CGSize, context _: EffectContext) -> ColorDrawing {
            switch input {
            case .scene(let transfer) where mixAmount > 0: drawn(in: transfer.space)
            case .scene, .display: .unchanged
            }
        }

        private func drawn(in space: ColorWorkingSpace) -> ColorDrawing {
            let formed = { (name: String, step: ColorDrawing.Step, stops: Float) in
                let gain = exp2(held(exposureEV, -24...24) + stops)
                let range = ColorRangeParameters(gain: gain, offset: bias * gain, low: -.infinity, high: .infinity)
                return ColorDrawing("range_\(name)", in: space, share: held(mixAmount, 0...1), steps: [.init(range), step])
            }
            let toned = { (hue: Float) in ToneCurveParameters(preserveHue: min(max(hue, 0), 1), inverted: inverted ? 1 : 0) }
            switch curve {
            case .aces(let hue):
                let record = toned(hue)
                return formed("aces_fitted", .init(record) { _ in .acesFitted(record) }, 0)
            case .pbrNeutral:
                let record = toned(0)
                return formed("pbr_neutral", .init(record) { _ in .pbrNeutral(record) }, 0)
            case .reinhard(let hue): return formed(ToneCurveParameters.function, .init(toned(hue)), 0)
            case .filmic(let white, let shoulder, let linear, let angle, let toe, let numerator, let denominator, let hue, let stops):
                let record = HableToneCurveParameters(
                    statistic: .init(), toneCurve: toned(hue), white: max(white, .leastNormalMagnitude), a: shoulder, b: linear, c: angle, d: max(toe, .ulpOfOne), e: numerator,
                    f: max(denominator, .ulpOfOne))
                return formed(HableToneCurveParameters.function, .init(record), stops)
            case .bt2390(let source, let peak, let white, let black, let knee):
                let record = EETFParameters(source: source, peak: peak, black: min(max(black, 0), 1), kneeOffset: knee, signal: DynamicRangeParameters(white: white, peak: peak))
                return source > 0 && peak > 0 && white > 0 ? formed(EETFParameters.function, .init(record), 0) : .unchanged
            }
        }
    }

    @MemberwiseInit(.public) public struct Clarity: DrawnEffect {
        public var radius: CGFloat = 8
        public var clarity: CGFloat = 0.4
        public var edge: Float = 0.75
        public var shadows: Float = 0
        public var highlights: Float = 0
        public var noise: Float = 0.02
        public var range: ClosedRange<Float> = -9...6

        private var tone: LocalToneParameters {
            let weights = Gamut.sRGB.luminanceWeights
            let spacing = edge > .ulpOfOne ? edge : .ulpOfOne
            let references = min(max(2, ((range.upperBound - range.lowerBound) / spacing).rounded(.up) + 1), 64)
            return LocalToneParameters(
                luminance: .init(x: weights.x, y: weights.y, z: weights.z), pivot: log2(0.18), contrast: SIMD2(1, 1), lift: .zero, reach: 2,
                detail: SIMD2(1 - min(max(shadows, 0), 1), 1 - min(max(highlights, 0), 1)), edge: spacing, noise: max(noise, 0), firstReference: range.lowerBound,
                referenceSpacing: (range.upperBound - range.lowerBound) / (references - 1), references: UInt32(references), gain: held(clarity, -1...2), coarsest: 0, measuredAir: 0, veilLevel: 0,
                veilPower: 1, haze: .init(air: .init(x: 1, y: 1, z: 1), strength: 0, minimumTransmission: 1, airTolerance: 0))
        }

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = NearbyToneParameters(tone: tone, radius: radius.isFinite ? Float(max(0, radius)) : 0)
            return EffectDraw(ColorFunction.tone, record, reach: .square(record.radius))
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let levels = max(1, Int(log2(max(1, radius / context.pixelLength)).rounded()))
            var local = ImageLocalTone(gains: Array(repeating: held(clarity, -1...2), count: levels))
            (local.edge, local.noise, local.range) = (max(edge, .ulpOfOne), max(noise, 0), range)
            local.detail = SIMD2(1 - min(max(shadows, 0), 1), 1 - min(max(highlights, 0), 1))
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                try local.passes(from: input, into: output)
            }
        }
    }

    // --- [COLOR]

    @MemberwiseInit(.public) public struct Mixer: ColorEffect {
        public var targetHue: CGFloat = 0.6
        public var saturationShift: CGFloat = 0
        public var luminanceShift: CGFloat = 0
        public var hueShift: Angle = .zero
        public var tintColor: Color? = nil
        public var tintAmount: CGFloat = 0
        public var transfer: Transfer = .sRGB
        public var width: Angle = .degrees(90)
        public var softness: Angle = .degrees(90)
        public var chroma: ClosedRange<Float> = 0.005...0.2
        public var isolated: Bool = false

        public var authoredColors: Set<Color> { .stated(tintColor) }

        public func drawing(in _: CGSize, context: EffectContext) -> ColorDrawing {
            let weights = Gamut.sRGB.luminanceWeights
            let light = tintColor.map(context.resolveLinearSRGB) ?? .zero
            let share = tintColor == nil ? 0 : held(tintAmount, 0...1)
            let open: Float = 128
            let within = HueWeightParameters(
                center: .init(x: Float(targetHue) + 1 / 6, y: chroma.upperBound + open / 2, z: 0.5), width: .init(x: Float(width.radians / (2 * .pi)), y: open, z: open),
                softness: .init(x: Float(softness.radians / (2 * .pi)), y: chroma.upperBound - chroma.lowerBound, z: 0), style: .stated(.linear, saturationScale: 1.4),
                luminance: .init(x: weights.x, y: weights.y, z: weights.z))
            let record = HueRangeParameters(
                within: within, shift: Float(hueShift.radians / (2 * .pi)), saturation: 1 + held(saturationShift, -1...2), gain: exp2(Float(luminanceShift)),
                tint: SIMD4(light.x, light.y, light.z, share), isolated: isolated ? 1 : 0)
            let changes = saturationShift != 0 || luminanceShift != 0 || hueShift != .zero || share > 0 || isolated
            return changes ? ColorDrawing(HueRangeParameters.function, in: transfer.space, steps: [.init(record)]) : .unchanged
        }
    }

    public struct GradientMap: ColorEffect {
        fileprivate static let heat: Self = {
            let colors: [SIMD3<Double>] = [SIMD3(0.05, 0.08, 0.35), SIMD3(0.10, 0.55, 0.78), SIMD3(0.95, 0.62, 0.12), SIMD3(1, 0.96, 0.85)]
            return Self(ColorGradient(colors: colors.map { color in PerceptualColor(gamut: .sRGB, encoded: color) }, interpolation: .oklab))
        }()

        private let colors: [SIMD4<Float>]
        public var mixAmount: CGFloat
        public var lightness: ClosedRange<Float>
        public var offset: Float = 0

        public init(_ gradient: ColorGradient, mixAmount: CGFloat = 1, lightness: ClosedRange<Float> = 0...1, samples: Int = 256) {
            let count = min(max(samples, 2), 4096)
            colors = (0..<count).compactMap { index in gradient.color(at: Double(index) / Double(count - 1))?.linearRGBA(.sRGB, premultiplied: false) }
            self.mixAmount = mixAmount
            self.lightness = lightness
        }

        public func drawing(in _: CGSize, context _: EffectContext) -> ColorDrawing {
            let weights = Gamut.sRGB.luminanceWeights
            let span = lightness.upperBound - lightness.lowerBound
            let record = ColorRampParameters(
                luminance: .init(x: weights.x, y: weights.y, z: weights.z), offset: offset, darkest: lightness.lowerBound, lightest: lightness.upperBound, colors: .init(), opacity: .init())
            let (ramp, opacity) = (ColorDrawing.Table([colors]), ColorDrawing.Table([colors.map { color in SIMD4(repeating: color.w) }]))
            let step = ColorDrawing.Step(record, tables: [ramp, opacity]) { device throws(RenderingError) in
                .ramp(record, colors: try EffectLibrary.table(ramp, on: device), opacity: try EffectLibrary.table(opacity, on: device))
            }
            return !colors.isEmpty && mixAmount > 0 && span.isNormal && span > 0 ? ColorDrawing("ramp", in: .linear, share: held(mixAmount, 0...1), steps: [step]) : .unchanged
        }
    }

    @MemberwiseInit(.public) public struct Blend: ColorEffect {
        public var color: Color? = nil
        public var opacity: CGFloat = 0.5
        public var mode: ShaderBlendMode = .normal
        public var space: BlendingSpace = .display()
        public var seed: UInt32 = 1

        public var authoredColors: Set<Color> { .stated(color) }

        public func drawing(in _: CGSize, context: EffectContext) -> ColorDrawing {
            let tone = context.resolveColor(color, fallback: \.accent, opacity: min(max(opacity, 0), 1))
            let light = EffectContext.convertLinearDisplayP3(tone, to: space == .signal ? .sRGB : .extendedLinearSRGB)
            let record = ColorFillParameters(color: SIMD4(light.x * light.w, light.y * light.w, light.z * light.w, light.w), blending: space.blending(mode), seed: seed)
            return ColorDrawing(ColorFillParameters.function, in: space == .signal ? .signal : .linear, steps: [.init(record)])
        }
    }

    @MemberwiseInit(.public) public struct Vignette: ColorEffect {
        public var strength: CGFloat = 0.45
        public var roundness: CGFloat = 1
        public var center: UnitPoint = .center
        public var reach: CGFloat = 2.2
        public var color: Color = .black
        public var highlights: CGFloat = 0
        public var barrel: CGFloat = 0

        public var authoredColors: Set<Color> { [color] }

        public func drawing(in size: CGSize, context: EffectContext) -> ColorDrawing {
            let light = context.resolveLinearSRGB(color)
            let diagonal = Float(hypot(size.width, size.height)) / 2
            let window = SIMD2(Float(size.width), Float(size.height) * held(roundness, 0.25...2)) / max(diagonal, .leastNormalMagnitude)
            let lens = Lens(
                projection: ProjectionParameters(
                    kind: .rectilinear, upright: 1, width: UInt32(max(1, size.width / context.pixelLength)), height: UInt32(max(1, size.height / context.pixelLength)), across: .clamp, down: .clamp,
                    center: SIMD2((0.5 - Float(center.x)) * window.x, (Float(center.y) - 0.5) * window.y), size: window, hasDistortion: 0, distortion: .init(), sweep: 0, focalRatio: 0,
                    panini: .zero, alpha: 0), focus: .init(),
                pupil: LensPupil(iris: Aperture(roundness: 1).record, axialColor: 0, spherical: 0, barrel: held(barrel, 0...1), swirl: 0))
            let record = LensVignette(color: .init(), lens: lens, opacity: held(strength, 0...1) * light.w, strength: Float(max(0, reach)), highlights: held(highlights, 0...1))
            let table = ColorDrawing.Table([[SIMD4(light.x, light.y, light.z, 1)]])
            return ColorDrawing(
                LensVignette.function, in: .linear,
                steps: [.init(record, tables: [table]) { device throws(RenderingError) in .lensVignette(record, color: try EffectLibrary.table(table, on: device)) }])
        }
    }

    // --- [MATTES]

    @MemberwiseInit(.public) public struct ChromaKey: ColorEffect {
        public var keyColor: Color = Color(.sRGB, red: 0, green: 1, blue: 0)
        public var strength: CGFloat = 1
        public var tolerance: CGFloat = 0.22
        public var softness: CGFloat = 0.12
        public var chroma: ClosedRange<Float> = 0.005...0.2
        public var spill: CGFloat = 0.5
        public var spillWidth: CGFloat = 0.08
        public var spillSoftness: CGFloat = 0.12

        public var authoredColors: Set<Color> { [keyColor] }

        public func drawing(in _: CGSize, context: EffectContext) -> ColorDrawing {
            let screen = context.resolveLinearSRGB(keyColor)
            let weights = Gamut.sRGB.luminanceWeights
            let record = ChromaKeyParameters(
                screen: .init(x: screen.x, y: screen.y, z: screen.z), strength: held(strength, 0...1), width: held(tolerance, 0...1), softness: held(softness, 0...1), chromaOnset: chroma.lowerBound,
                chromaFull: chroma.upperBound, spill: held(spill, 0...1), spillWidth: held(spillWidth, 0...1), spillSoftness: held(spillSoftness, 0...1),
                luminance: .init(x: weights.x, y: weights.y, z: weights.z))
            return ColorDrawing(ChromaKeyParameters.function, in: .linear, steps: [.init(record)])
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

        private func matte(in context: EffectContext) -> ThresholdMatteParameters {
            let weights = Gamut.sRGB.luminanceWeights
            let light = { (color: SIMD4<Float>) in
                let linear = EffectContext.convertLinearDisplayP3(color, to: .extendedLinearSRGB)
                return SIMD4(linear.x * linear.w, linear.y * linear.w, linear.z * linear.w, linear.w)
            }
            return ThresholdMatteParameters(
                foreground: light(context.resolveColor(foreground, fallback: \.primaryInk)), background: background.map { color in light(context.resolveRGBA(color)) } ?? .zero,
                threshold: held(threshold, 0...1), softness: held(softness, 0...1), luminance: .init(x: weights.x, y: weights.y, z: weights.z))
        }

        private var radius: Float { Float(contourRadius).isFinite ? Float(max(0, contourRadius)) : 0 }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let matte = matte(in: context)
            switch mode {
            case .threshold: return ColorDrawing(ThresholdMatteParameters.function, in: .linear, steps: [.init(matte)]).inline
            case .edgeContour:
                let step = ColorDrawing.Step(EdgeMatteParameters(matte: matte, reach: radius)) { _ in ImageColorStep(matte) }
                return EffectDraw(ColorFunction.edges, ColorView(space: .linear, share: 1), payload: step.bytes, reach: .square(radius * Float(context.pixelLength)))
            }
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let matte = matte(in: context)
            switch mode {
            case .threshold:
                try ColorDrawing(ThresholdMatteParameters.function, in: .linear, steps: [.init(matte)]).encode(
                    source: source, destination: destination, context: context, session: session, into: &graph)
            case .edgeContour:
                let edges = EdgeMatteParameters(matte: matte, reach: radius)
                try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ in
                    [Pass("edge_matte", bindings: Pass.bindings([output, input], buffers: [.value(edges)]), library: .rendering)]
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ColorGradeEffect.GradientMap { public static var thermal: Self { .heat } }
extension SurfaceEffect where Self == ColorGradeEffect.Clarity { public static var clarity: Self { Self() } }
extension SurfaceEffect where Self == ColorGradeEffect.Vignette { public static var vignette: Self { Self() } }
extension SurfaceEffect where Self == ColorGradeEffect.ChromaKey { public static var chromaKey: Self { Self() } }
extension SurfaceEffect where Self == ColorGradeEffect.Threshold { public static var threshold: Self { Self() } }

private func held(_ value: CGFloat, _ range: ClosedRange<CGFloat>) -> Float { Float(min(max(range.lowerBound, value), range.upperBound)) }

extension PackedFloat3 { fileprivate init(repeating value: Float) { self.init(x: value, y: value, z: value) } }

extension GradingStyleParameters {
    fileprivate static func stated(_ style: GradingStyle, saturationScale: Float) -> Self {
        let level = { (value: Float) in PackedFloat3(repeating: value) }
        return Self(
            saturationScale: saturationScale, style: style,
            encoding: LogCurveParameters(
                log2Slope: level(1), logSideOffset: level(0), linearSideSlope: level(1), linearSideOffset: level(0), hasCamera: 0, linearSideBreak: level(0), linearSlope: level(1)))
    }
}

extension PrimaryColorParameters {
    fileprivate init(gain: SIMD3<Float>, gamma: Float) {
        let weights = Gamut.sRGB.luminanceWeights
        let scale = SIMD3(powf(max(gain.x, 0), 1 / gamma), powf(max(gain.y, 0), 1 / gamma), powf(max(gain.z, 0), 1 / gamma))
        self.init(
            offset: .init(repeating: 0), anchor: 0, scale: .init(x: scale.x, y: scale.y, z: scale.z), black: 0, white: 1, power: .init(repeating: gamma),
            luminance: .init(x: weights.x, y: weights.y, z: weights.z), saturation: 1, vibrance: 0, clampBlack: -.infinity, clampWhite: .infinity, lift: .init(repeating: 0), preserveHue: 0)
    }
}
