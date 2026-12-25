internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import ShadingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum InterfaceFunction: String, EffectFunction {
    case controlMerge = "control_merge"
    case contentMerge = "content_merge"
    case pointerLight = "pointer_light"
    case contrastVeil = "contrast_veil"
    case mappedContrastVeil = "mapped_contrast_veil"
    case spotlight
    case layerSpotlight = "layer_spotlight"
    case selectionAnts = "selection_ants"
    case voiceOrb = "voice_orb"
    case pixelLoupe = "pixel_loupe"
    case liquidLevel = "liquid_level"
    case holdFill = "hold_fill"
    case scanReveal = "scan_reveal"

    var usage: Shader.UsageType {
        switch self {
        case .contentMerge, .contrastVeil, .mappedContrastVeil, .layerSpotlight, .pixelLoupe: .layerEffect
        case .controlMerge, .pointerLight, .spotlight, .selectionAnts, .voiceOrb, .liquidLevel, .holdFill, .scanReveal: .colorEffect
        }
    }
}

public struct SurfaceRegion: Equatable, Sendable {
    public let frame: CGRect
    public let radii: RectangleCornerRadii

    public init(_ frame: CGRect, radii: RectangleCornerRadii = .init()) {
        self.frame = frame.standardized
        self.radii = radii
    }

    public init(_ frame: CGRect, radius: CGFloat) { self.init(frame, radii: .init(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius)) }

    fileprivate var isDrawable: Bool { !frame.isEmpty && !frame.isInfinite && frame.minX.isFinite && frame.minY.isFinite && frame.width.isFinite && frame.height.isFinite }

    fileprivate func record(isRTL: Bool, offset: CGPoint = .zero) -> RegionRecord {
        RegionRecord(rectangle: SIMD4(Float(frame.minX + offset.x), Float(frame.minY + offset.y), Float(frame.width), Float(frame.height)), radii: corners(isRTL: isRTL))
    }

    private func corners(isRTL: Bool) -> SIMD4<Float> {
        let normal = SIMD4(Float(radii.topLeading), Float(radii.topTrailing), Float(radii.bottomLeading), Float(radii.bottomTrailing))
        return isRTL ? SIMD4(normal.y, normal.x, normal.w, normal.z) : normal
    }

    fileprivate func fillRadius(from press: CGPoint, progress: CGFloat, isRTL: Bool) -> CGFloat {
        let point = CGPoint(x: min(max(press.x, frame.minX), frame.maxX) - frame.minX, y: min(max(press.y, frame.minY), frame.maxY) - frame.minY)
        let far = hypot(max(point.x, frame.width - point.x), max(point.y, frame.height - point.y))
        let width = frame.width
        let height = frame.height
        let radii = corners(isRTL: isRTL)
        let count = 64
        let rows = (0..<count).map { row in
            let y = (CGFloat(row) + 0.5) * height / CGFloat(count)
            let top = y < height / 2
            let left = CGFloat(top ? radii.x : radii.z)
            let right = CGFloat(top ? radii.y : radii.w)
            let distance = top ? y : height - y
            let inset = { (radius: CGFloat) -> CGFloat in
                let r = min(max(radius * 1.52866495, 0), min(width, height) / 2)
                let offset = r > 0 ? max(0, 1 - distance / r) : 0
                return r * (1 - pow(1 - pow(offset, 3.2588473), 1 / 3.2588473))
            }
            return (y: y - point.y, left: inset(left) - point.x, right: width - inset(right) - point.x)
        }
        let target = rows.reduce(0) { area, row in area + row.right - row.left } * progress
        let interval = (0..<16).reduce((lower: CGFloat.zero, upper: far)) { range, _ in
            let radius = (range.lower + range.upper) / 2
            let area = rows.reduce(CGFloat.zero) { area, row in
                let half = sqrt(max(0, (radius - abs(row.y)) * (radius + abs(row.y))))
                return area + max(0, min(row.right, half) - max(row.left, -half))
            }
            return area < target ? (radius, range.upper) : (range.lower, radius)
        }
        return (interval.lower + interval.upper) / 2
    }
}

public struct SelectionAnts: Equatable, Sendable {
    public enum Distance: Equatable, Sendable {
        case signed
        case normalized(range: CGFloat)
    }

    public let first: Color
    public let second: Color
    public let dash: CGFloat
    public let width: CGFloat
    public let speed: CGFloat

    public init(first: Color = .white, second: Color = .black, dash: CGFloat = 5, width: CGFloat = 1, speed: CGFloat = 18) {
        self.first = first
        self.second = second
        self.dash = dash
        self.width = width
        self.speed = speed
    }

    fileprivate func record(phase: CGFloat, pixel: CGFloat, distance: Distance, context: EffectContext) -> SelectionAntsRecord {
        let range: CGFloat =
            switch distance {
            case .signed: 0
            case .normalized(let range): max(pixel, range)
            }
        let dash = max(pixel, dash)
        return SelectionAntsRecord(
            first: context.resolveLinearSRGB(first), second: context.resolveLinearSRGB(second), phase: Float((phase + context.time * speed).truncatingRemainder(dividingBy: 2 * dash)),
            dash: Float(dash), width: Float(max(0, width)), range: Float(range))
    }

    public func encode(
        distance: any MTLTexture, into output: any MTLTexture, graph: inout PassGraph, encoding: Distance = .signed, over source: (any MTLTexture)? = nil, phase: CGFloat = 0,
        context: EffectContext = .idle
    ) throws(RenderingError) {
        try output.validateWrite(inputs: [distance, source].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        let record = record(phase: phase, pixel: 1, distance: encoding, context: context)
        let frame = EffectFrameRecord(pixel: 1, encoding: context.destination.stored(in: output.pixelFormat).displayEncoding, size: Int32(MemoryLayout<SelectionAntsRecord>.size))
        try EffectLibrary.encode([EffectLibrary.pass("selection_ants_field", textures: [output, distance, source], buffers: [.value(frame), .value(record)])], into: &graph)
    }
}

public struct VoiceOrbActivity: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case listening
        case thinking
        case speaking
    }

    public let phase: Double
    public let level: Double
    public let bands: SIMD3<Double>
    public let mix: SIMD3<Double>

    public init(state: State = .listening, phase: Double = 0, level: Double = 0, bands: SIMD3<Double> = .zero) { self.init(phase: phase, level: level, bands: bands, mix: state.mix) }

    private init(phase: Double, level: Double, bands: SIMD3<Double>, mix: SIMD3<Double>) {
        self.phase = phase
        self.level = level
        self.bands = bands
        self.mix = mix
    }

    public func advancing(
        by elapsed: Double, toward state: State, level target: Double, bands targetBands: SIMD3<Double>, response: Double = 0.12, restRate: Double = 0.24, levelRate: Double = 0.95,
        speechRate: Double = 0.5
    ) -> Self {
        let elapsed = elapsed.isFinite ? max(0, elapsed) : 0
        let target = min(max(0, target), 1)
        let response = max(0.001, response)
        let blend = -expm1(-elapsed / response)
        let level = self.level + (target - self.level) * blend
        let bands = bands + (targetBands - bands) * blend
        let mix = mix + (state.mix - mix) * blend
        let stableRate = restRate + levelRate * target + speechRate * state.mix.z
        let transientRate = levelRate * (self.level - target) + speechRate * (self.mix.z - state.mix.z)
        let phase = phase + stableRate * elapsed + transientRate * response * blend
        return Self(phase: phase, level: level, bands: bands, mix: mix)
    }
}

extension VoiceOrbActivity.State {
    fileprivate var mix: SIMD3<Double> {
        switch self {
        case .listening: SIMD3(1, 0, 0)
        case .thinking: SIMD3(0, 1, 0)
        case .speaking: SIMD3(0, 0, 1)
        }
    }
}

public struct VoiceOrbAppearance: Equatable, Sendable {
    public var ribbon: Color
    public var highlight: Color
    public var highlightPosition: UnitPoint
    public var opacity: ClosedRange<Float>
    public var gloss: Float
    public var highlightGain: Float
    public var ribbonGain: Float
    public var haloGain: Float

    public init(
        ribbon: Color = Color(.sRGBLinear, red: 0.75, green: 0.90, blue: 1), highlight: Color = .white, highlightPosition: UnitPoint = UnitPoint(x: 0.26, y: 0.22),
        opacity: ClosedRange<Float> = 0.68...0.96, gloss: Float = 28, highlightGain: Float = 0.85, ribbonGain: Float = 1, haloGain: Float = 1
    ) {
        self.ribbon = ribbon
        self.highlight = highlight
        self.highlightPosition = highlightPosition
        self.opacity = opacity
        self.gloss = gloss
        self.highlightGain = highlightGain
        self.ribbonGain = ribbonGain
        self.haloGain = haloGain
    }
}

public enum InterfaceEffect: DrawnEffect {
    public struct MergeRegion: Equatable, Sendable {
        public let shape: SurfaceRegion
        public let fill: Color?

        public init(_ shape: SurfaceRegion, fill: Color? = nil) {
            self.shape = shape
            self.fill = fill
        }
    }

    public struct Pointer: Equatable, Sendable {
        public let position: CGPoint
        public let presence: CGFloat
        private let velocity: AnimatableValues<CGFloat, CGFloat, CGFloat>

        public init(at position: CGPoint, presence: CGFloat = 1) { self.init(at: position, presence: presence, velocity: .zero) }

        private init(at position: CGPoint, presence: CGFloat, velocity: AnimatableValues<CGFloat, CGFloat, CGFloat>) {
            self.position = position
            self.presence = min(max(presence, 0), 1)
            self.velocity = velocity
        }

        public func advancing(toward position: CGPoint?, by elapsed: Double, spring: Spring = .smooth(duration: 0.15)) -> Self {
            let target = position ?? self.position
            let destination = AnimatableValues(target.x, target.y, position == nil ? CGFloat.zero : 1)
            var sample = AnimatableValues(self.position.x, self.position.y, presence)
            var velocity = self.velocity
            spring.update(value: &sample, velocity: &velocity, target: destination, deltaTime: elapsed.isFinite ? max(0, elapsed) : 0)
            let (x, y, presence) = sample.value
            return Self(at: CGPoint(x: x, y: y), presence: presence, velocity: velocity)
        }
    }

    public struct LiquidLevel: Equatable, Sendable {
        public let value: CGFloat
        public let tilt: CGFloat
        private let velocity: AnimatableValues<CGFloat, CGFloat>

        public init(_ value: CGFloat, tilt: CGFloat = 0) { self.init(value, tilt: tilt, velocity: .zero) }

        private init(_ value: CGFloat, tilt: CGFloat, velocity: AnimatableValues<CGFloat, CGFloat>) {
            self.value = min(max(0, value), 1)
            self.tilt = tilt
            self.velocity = velocity
        }

        public func advancing(toward value: CGFloat, by elapsed: Double, tilt: CGFloat = 0, spring: Spring = .smooth) -> Self {
            var sample = AnimatableValues(self.value, self.tilt)
            var velocity = self.velocity
            spring.update(value: &sample, velocity: &velocity, target: AnimatableValues(min(max(0, value), 1), tilt), deltaTime: elapsed.isFinite ? max(0, elapsed) : 0)
            let (value, tilt) = sample.value
            return Self(value, tilt: tilt, velocity: velocity)
        }
    }

    public enum SpotlightSource: Equatable, Sendable {
        case color
        case layer
    }

    case controlMerge([MergeRegion], radius: CGFloat = 10, fill: Color = .clear, rim: Color = .clear, rimWidth: CGFloat = 0, light: Angle = .degrees(53.13), lightShare: CGFloat = 0.12)
    case mergedContent([SurfaceRegion], radius: CGFloat = 10, rim: Color = .clear, rimWidth: CGFloat = 0, light: Angle = .degrees(53.13), lightShare: CGFloat = 0.12)
    case pointerLight(Pointer, radius: CGFloat = 120, color: Color = .white, borderWidth: CGFloat = 1, cornerRadius: CGFloat = 12, fillIntensity: CGFloat = 0.12, falloffPower: CGFloat = 1)
    case contrastVeil(
        text: Color, ratio: CGFloat = 4.5, limit: CGFloat = 1, softness: CGFloat = 0.02, blurRadius: CGFloat = 4, luminance: Image? = nil, historyWeight: CGFloat = 0, centerShare: CGFloat = 0.4)
    case spotlight(
        [SurfaceRegion], dim: Color = .black.opacity(0.6), feather: CGFloat = 14, rim: Color = .clear, rimWidth: CGFloat = 0, desaturation: CGFloat = 0, source: SpotlightSource = .color,
        falloffPower: CGFloat = 1, following: Pointer? = nil)
    case selectionAnts(distance: Image, range: CGFloat, style: SelectionAnts = SelectionAnts(), phase: CGFloat = 0)
    case voiceOrb(
        VoiceOrbActivity, listening: Color = .cyan, thinking: Color = .indigo, speaking: Color = .mint, rim: CGFloat = 8, noiseFrequency: CGFloat = 2, turbulence: CGFloat = 1, emission: CGFloat = 1,
        seed: UInt32 = 71, appearance: VoiceOrbAppearance = VoiceOrbAppearance())
    case pixelLoupe(center: CGPoint, zoom: CGFloat, region: SurfaceRegion? = nil, marked: SIMD2<Int32> = .zero, grid: Color = .black.opacity(0.5), mark: Color = .white)
    case liquidLevel(
        LiquidLevel, amplitude: CGFloat = 4, phase: Double? = nil, top: Color = .cyan, bottom: Color = .blue, rim: Color = .white.opacity(0.55), region: SurfaceRegion? = nil, meniscus: CGFloat = 2,
        waveCount: SIMD2<Float> = SIMD2(1.65, 2.8), waveRate: SIMD2<Double> = SIMD2(1, -0.7), noise: CGFloat = 0.16, seed: UInt32 = 0, backWaveRate: SIMD2<Double>? = nil)
    case holdFill(progress: CGFloat, press: CGPoint, region: SurfaceRegion? = nil, fill: Color = .accentColor, rim: Color = .white, edgeWidth: CGFloat = 1.5)
    case scanReveal(
        progress: CGFloat, angle: Angle = .zero, bandWidth: CGFloat = 18, analysis: Image, color: Color = .cyan, gridSpacing: CGFloat = 16, decay: CGFloat = 80, bandFeather: CGFloat = 0.25,
        regionTint: Color? = nil, regionOpacity: CGFloat = 0.35, gridOpacity: CGFloat = 0.3)

    public var drivers: EffectDriver {
        switch self {
        case .selectionAnts(_, _, let style, _) where style.speed != 0: .clock
        case .liquidLevel(let level, let amplitude, nil, _, _, _, _, _, _, let rate, _, _, let back)
        where level.value > 0 && level.value < 1 && amplitude > 0 && (rate != .zero || (back ?? .zero) != .zero): .clock
        case .controlMerge, .mergedContent, .pointerLight, .contrastVeil, .spotlight, .selectionAnts, .voiceOrb, .pixelLoupe, .liquidLevel, .holdFill, .scanReveal: []
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .controlMerge(let regions, _, let fill, let rim, _, _, _): Set(regions.compactMap(\.fill)).union([fill, rim])
        case .mergedContent(_, _, let rim, _, _, _): [rim]
        case .pointerLight(_, _, let color, _, _, _, _): [color]
        case .scanReveal(_, _, _, _, let color, _, _, _, let tint, _, _): [color, tint ?? color]
        case .contrastVeil(let text, _, _, _, _, _, _, _): [text]
        case .spotlight(_, let dim, _, let rim, _, _, _, _, _): [dim, rim]
        case .selectionAnts(_, _, let style, _): [style.first, style.second]
        case .voiceOrb(_, let first, let second, let third, _, _, _, _, _, let appearance): [first, second, third, appearance.ribbon, appearance.highlight]
        case .liquidLevel(_, _, _, let first, let second, let third, _, _, _, _, _, _, _): [first, second, third]
        case .pixelLoupe(_, _, _, _, let first, let second), .holdFill(_, _, _, let first, let second, _): [first, second]
        }
    }

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let pixel = context.pixelLength
        let fallback = SurfaceRegion(CGRect(origin: .zero, size: size), radius: CGFloat(context.theme.cornerRadius))
        let color = context.resolveLinearSRGB
        let unit: (CGFloat) -> Float = { value in Float(min(max(0, value), 1)) }
        let positive: (CGFloat) -> Float = { value in Float(max(0, value)) }
        let resolved: (SurfaceRegion) -> RegionRecord = { region in region.record(isRTL: context.isRTL) }
        let bearing: (Angle) -> SIMD2<Float> = { angle in SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))) }
        func merged(_ regions: [MergeRegionRecord], function: InterfaceFunction, radius: CGFloat, rim: Color, width: CGFloat, light: Angle, share: CGFloat) -> EffectDraw {
            let regions = regions.prefix(Int(shader_most_regions))
            let radius = max(0, radius)
            let support = radius * log(CGFloat(max(1, regions.count)) / CGFloat(Float16.ulpOfOne))
            let edge = bearing(light)
            let lamp = MaterialLighting.Light(direction: SIMD3(edge.x, edge.y, 1), intensity: .pi * unit(share))
            let room = MaterialLighting(roughness: 0.4, environment: 0, lights: [lamp]).illumination(in: context)
            let reach = function == .contentMerge ? support + max(width, pixel) + pixel : 0
            let record = ControlMergeRecord(
                rimColor: color(rim), room: room.record, radius: Float(radius), rim: positive(width), reach: Float(reach), relief: Float(radius) * unit(share), index: 1.5, support: Float(support),
                regions: UInt32(regions.count))
            return EffectDraw(function, record, payload: Data(elements: Array(regions)) + room.lamps, reach: CGSize(width: reach, height: reach))
        }
        switch self {
        case .controlMerge(let regions, let radius, let fill, let rim, let width, let light, let share):
            let records = regions.compactMap { region in region.shape.isDrawable ? MergeRegionRecord(region: resolved(region.shape), fill: color(region.fill ?? fill)) : nil }
            return merged(records, function: .controlMerge, radius: radius, rim: rim, width: width, light: light, share: share)
        case .mergedContent(let regions, let radius, let rim, let width, let light, let share):
            let records = regions.compactMap { region in region.isDrawable ? MergeRegionRecord(region: resolved(region), fill: .zero) : nil }
            return merged(records, function: .contentMerge, radius: radius, rim: rim, width: width, light: light, share: share)
        case .pointerLight(let light, let radius, let tint, let borderWidth, let cornerRadius, let intensity, let falloff):
            let record = PointerLightRecord(
                color: color(tint), radii: SIMD4(repeating: positive(cornerRadius)), position: SIMD2(Float(light.position.x), Float(light.position.y)), radius: Float(max(pixel, radius)),
                presence: Float(light.presence), border: positive(borderWidth), fill: unit(intensity), falloff: max(.leastNormalMagnitude, positive(falloff)))
            return EffectDraw(InterfaceFunction.pointerLight, record)
        case .contrastVeil(let text, let ratio, let limit, let softness, let blur, let luminance, let history, let center):
            let reach = !context.reduceTransparency && luminance == nil && center < 1 ? max(0, blur * budget.sampleScale) : 0
            let ink = color(text)
            let luma = PerceptualColor.relativeLuminance(linearSRGB: SIMD3(Double(ink.x), Double(ink.y), Double(ink.z)))
            let offset: Float = 0.05
            let text = Float(max(0, luma)) + offset
            let ratio = Float(max(1, ratio))
            let dark = text / ratio - offset
            let light = text * ratio - offset
            let pole: Float = text * text >= offset * (1 + offset) ? 0 : 1
            let record = ContrastVeilRecord(dark: dark, light: light, pole: pole, limit: unit(limit), softness: positive(softness), blur: Float(reach), history: unit(history), center: unit(center))
            return EffectDraw(luminance == nil ? InterfaceFunction.contrastVeil : .mappedContrastVeil, record, images: [luminance], reach: CGSize(width: reach, height: reach))
        case .spotlight(let regions, let dim, let feather, let rim, let width, let desaturation, let source, let falloff, let pointer):
            let offset = pointer?.position ?? .zero
            let lit = regions.filter(\.isDrawable).prefix(Int(shader_most_regions)).map { region in region.record(isRTL: context.isRTL, offset: offset) }
            let presence = unit(pointer?.presence ?? 1)
            let attenuation = SIMD4<Float>(1, 1, 1, presence)
            let record = SpotlightRecord(
                dim: color(dim) * attenuation, rimColor: color(rim) * attenuation, feather: positive(feather), rim: positive(width), desaturation: unit(desaturation) * presence,
                falloff: max(.leastNormalMagnitude, positive(falloff)), regions: UInt32(lit.count))
            let function: InterfaceFunction =
                switch source {
                case .color: .spotlight
                case .layer: .layerSpotlight
                }
            return EffectDraw(function, record, payload: Data(elements: lit))
        case .selectionAnts(let distance, let range, let style, let phase):
            return EffectDraw(InterfaceFunction.selectionAnts, style.record(phase: phase, pixel: pixel, distance: .normalized(range: range), context: context), images: [distance])
        case .voiceOrb(let state, let listening, let thinking, let speaking, let rim, let frequency, let turbulence, let emission, let seed, let appearance):
            let mix = SIMD3<Float>(state.mix)
            let origin = appearance.highlightPosition
            let glint = MaterialLighting.Light(
                direction: SIMD3(Float(2 * origin.x - 1), Float(2 * origin.y - 1), 1), intensity: max(0, appearance.highlightGain), color: appearance.highlight, angularRadius: 0.1)
            let room = MaterialLighting(roughness: pow(2 / (max(1, appearance.gloss) + 2), 0.25), lights: [glint]).illumination(in: context)
            let tones = SIMD3<Float>(state.bands)
            let record = VoiceOrbRecord(
                color: color(listening) * mix.x + color(thinking) * mix.y + color(speaking) * mix.z, ribbon: color(appearance.ribbon), room: room.record,
                bands: PackedFloat3(x: tones.x, y: tones.y, z: tones.z), level: Float(state.level), opacity: SIMD2(appearance.opacity.lowerBound, appearance.opacity.upperBound), index: 1.5,
                agitation: mix.y, phase: Float(state.phase.truncatingRemainder(dividingBy: 1)), rim: positive(rim), frequency: positive(frequency), turbulence: positive(turbulence),
                emission: positive(emission), ribbonGain: max(0, appearance.ribbonGain), haloGain: max(0, appearance.haloGain), resting: 0.35, haze: 0.2, sheet: 0.18, swirl: 1.4, depth: 1.6,
                seed: seed)
            return EffectDraw(InterfaceFunction.voiceOrb, record, payload: room.lamps)
        case .pixelLoupe(let center, let magnification, let region, let marked, let grid, let mark):
            let region = region ?? fallback
            let zoom = magnification.isFinite ? max(1, magnification) : 1
            let anchor = CGPoint(x: region.frame.midX, y: region.frame.midY)
            let safeCenter = CGPoint(x: center.x.isFinite ? center.x : anchor.x, y: center.y.isFinite ? center.y : anchor.y)
            let reach = CGSize(
                width: abs(safeCenter.x - anchor.x) + region.frame.width / 2 * (1 - 1 / zoom) + pixel, height: abs(safeCenter.y - anchor.y) + region.frame.height / 2 * (1 - 1 / zoom) + pixel)
            let record = PixelLoupeRecord(
                region: resolved(region), grid: color(grid), mark: color(mark), center: SIMD2(Float(safeCenter.x), Float(safeCenter.y)), anchor: SIMD2(Float(anchor.x), Float(anchor.y)),
                marked: SIMD2<Float>(marked), onset: SIMD2(5, 7), zoom: Float(zoom))
            return EffectDraw(InterfaceFunction.pixelLoupe, record, reach: reach)
        case .liquidLevel(let level, let amplitude, let phase, let top, let bottom, let rim, let region, let meniscus, let waves, let rate, let noise, let seed, let back):
            let time = phase ?? context.time
            func turns(_ rate: SIMD2<Double>) -> SIMD2<Float> {
                let angle = rate * time
                return SIMD2(Float(angle.x.truncatingRemainder(dividingBy: 1)), Float(angle.y.truncatingRemainder(dividingBy: 1)))
            }
            let record = LiquidLevelRecord(
                region: resolved(region ?? fallback), top: color(top), bottom: color(bottom), rim: color(rim), waves: waves, phase: turns(rate), backPhase: turns(back ?? -0.72 * rate),
                back: SIMD2(0.85, 0.42), value: unit(level.value), tilt: Float(level.tilt), amplitude: positive(amplitude), meniscus: positive(meniscus), noise: positive(noise), crest: 0.4, seed: seed)
            return EffectDraw(InterfaceFunction.liquidLevel, record)
        case .holdFill(let progress, let press, let region, let fill, let rim, let edgeWidth):
            let region = region ?? fallback
            let held = progress.isFinite ? min(max(progress, 0), 1) : 0
            let safePress = CGPoint(x: press.x.isFinite ? press.x : region.frame.midX, y: press.y.isFinite ? press.y : region.frame.midY)
            let point = CGPoint(x: min(max(safePress.x, region.frame.minX), region.frame.maxX), y: min(max(safePress.y, region.frame.minY), region.frame.maxY))
            let radius = held > 0 && held < 1 && region.isDrawable ? region.fillRadius(from: point, progress: held, isRTL: context.isRTL) : 0
            let record = HoldFillRecord(
                region: resolved(region), fill: color(fill), rim: color(rim), press: SIMD2(Float(point.x), Float(point.y)), progress: Float(held), radius: Float(radius), edge: positive(edgeWidth),
                wake: SIMD2(Float(max(5 * edgeWidth, 6 * pixel)), 0.28))
            return EffectDraw(InterfaceFunction.holdFill, record)
        case .scanReveal(let progress, let angle, let width, let analysis, let ink, let grid, let decay, let feather, let tint, let opacity, let guides):
            let region = color(tint ?? ink)
            let record = ScanRevealRecord(
                color: color(ink), tint: SIMD4(region.x, region.y, region.z, region.w * unit(opacity)), axis: bearing(angle), progress: unit(progress), width: Float(max(pixel, width)),
                grid: Float(max(pixel, grid)), decay: Float(max(pixel, decay)), feather: unit(feather), guides: unit(guides), base: 0.2, fade: 0.08)
            return EffectDraw(InterfaceFunction.scanReveal, record, images: [analysis])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VisualEffect {
    public func pointerLight(
        at pointer: InterfaceEffect.Pointer, in space: NamedCoordinateSpace, proxy: GeometryProxy, radius: CGFloat = 120, color: Color = .white, borderWidth: CGFloat = 1, cornerRadius: CGFloat = 12,
        fillIntensity: CGFloat = 0.12, falloffPower: CGFloat = 1, context: EffectContext = .idle
    ) -> some VisualEffect {
        let origin = proxy.frame(in: space).origin
        let local = InterfaceEffect.Pointer(at: CGPoint(x: pointer.position.x - origin.x, y: pointer.position.y - origin.y), presence: pointer.presence)
        return surfaceEffect(
            InterfaceEffect.pointerLight(local, radius: radius, color: color, borderWidth: borderWidth, cornerRadius: cornerRadius, fillIntensity: fillIntensity, falloffPower: falloffPower),
            in: proxy, context: context)
    }
}
