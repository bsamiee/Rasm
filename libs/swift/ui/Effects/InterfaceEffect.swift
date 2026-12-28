internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum InterfaceFunction: String, EffectFunction {
    case controlMerge = "control_merge"
    case contentMerge = "content_merge"
    case pointerLight = "pointer_light"
    case contrastVeil = "contrast_veil"
    case spotlight
    case spotlightColor = "spotlight_color"
    case selectionAnts = "selection_ants"
    case voiceOrb = "voice_orb"
    case pixelLoupe = "pixel_loupe"
    case liquidLevel = "liquid_level"
    case holdFill = "hold_fill"
    case scanReveal = "scan_reveal"

    var usage: Shader.UsageType {
        switch self {
        case .contentMerge, .contrastVeil, .spotlight, .pixelLoupe: .layerEffect
        case .controlMerge, .pointerLight, .spotlightColor, .selectionAnts, .voiceOrb, .liquidLevel, .holdFill, .scanReveal: .colorEffect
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

    fileprivate static func whole(_ size: CGSize, in context: EffectContext) -> Self { Self(CGRect(origin: .zero, size: size), radius: CGFloat(context.theme.cornerRadius)) }

    fileprivate var isDrawable: Bool { !frame.isEmpty && !frame.isInfinite && frame.minX.isFinite && frame.minY.isFinite && frame.width.isFinite && frame.height.isFinite }

    fileprivate func record(isRTL: Bool, offset: CGPoint = .zero) -> shader_region {
        shader_region(rectangle: SIMD4(Float(frame.minX + offset.x), Float(frame.minY + offset.y), Float(frame.width), Float(frame.height)), radii: corners(isRTL: isRTL))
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

@MemberwiseInit(.public) public struct SelectionAnts: Equatable, Sendable {
    public enum Distance: Equatable, Sendable {
        case signed
        case normalized(range: CGFloat)
    }

    public var first: Color = .white
    public var second: Color = .black
    public var dash: CGFloat = 5
    public var width: CGFloat = 1
    public var speed: CGFloat = 18

    fileprivate func record(phase: CGFloat, pixel: CGFloat, distance: Distance, context: EffectContext) -> shader_selection_ants {
        let range: CGFloat =
            switch distance {
            case .signed: 0
            case .normalized(let range): max(pixel, range)
            }
        let dash = max(pixel, dash)
        return shader_selection_ants(
            first: context.resolveLinearSRGB(first), second: context.resolveLinearSRGB(second), phase: Float((phase + context.time * speed).truncatingRemainder(dividingBy: 2 * dash)),
            dash: Float(dash), width: Float(max(0, width)), range: Float(range))
    }

    public func encode(
        distance: any MTLTexture, into output: any MTLTexture, graph: inout PassGraph, encoding: Distance = .signed, over source: (any MTLTexture)? = nil, phase: CGFloat = 0,
        context: EffectContext = .idle
    ) throws(RenderingError) {
        let record = record(phase: phase, pixel: 1, distance: encoding, context: context)
        let frame = shader_effect_frame(pixel: 1, encoding: context.destination.stored(in: output.pixelFormat).displayEncoding, size: Int32(MemoryLayout<shader_selection_ants>.size))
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

@MemberwiseInit(.public) public struct VoiceOrbAppearance: Equatable, Sendable {
    public var ribbon: Color = Color(.sRGBLinear, red: 0.75, green: 0.90, blue: 1)
    public var highlight: Color = .white
    public var highlightPosition: UnitPoint = UnitPoint(x: 0.26, y: 0.22)
    public var opacity: ClosedRange<Float> = 0.68...0.96
    public var gloss: Float = 28
    public var highlightGain: Float = 0.85
    public var ribbonGain: Float = 1
    public var haloGain: Float = 1
    public var refractiveIndex: Float = 1.5
    public var resting: Float = 0.35
    public var haze: Float = 0.2
    public var sheet: Float = 0.18
    public var swirl: Float = 1.4
    public var depth: Float = 1.6
}

public enum InterfaceEffect: Sendable {
    fileprivate static let mostRegions = Int(shader_most_regions)

    public struct MergeRegion: Equatable, Sendable {
        public let shape: SurfaceRegion
        public let fill: Color?

        public init(_ shape: SurfaceRegion, fill: Color? = nil) {
            self.shape = shape
            self.fill = fill
        }
    }

    @MemberwiseInit(.public) public struct Pointer: Equatable, Sendable {
        public var position: CGPoint
        public var presence: CGFloat = 1
    }

    public enum SpotlightSource: Equatable, Sendable {
        case color
        case layer
    }

    // --- [MERGING]

    @MemberwiseInit(.public) public struct MergeRim: Equatable, Sendable {
        public var color: Color = .clear
        public var width: CGFloat = 0
        public var light: Angle = .degrees(53.13)
        public var lightShare: CGFloat = 0.12
        public var relief: CGFloat? = nil
        public var refractiveIndex: Float = 1.5
    }

    @MemberwiseInit(.public) public struct ControlMerge: DrawnEffect {
        public var regions: [MergeRegion]
        public var radius: CGFloat = 10
        public var fill: Color = .clear
        public var rim: MergeRim = MergeRim()

        public var authoredColors: Set<Color> { Set(regions.compactMap(\.fill)).union([fill, rim.color]) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let records = regions.filter(\.shape.isDrawable).prefix(mostRegions).map { region in
                shader_merge_region(region: region.shape.record(isRTL: context.isRTL), fill: context.resolveLinearSRGB(region.fill ?? fill))
            }
            return rim.draw(records, function: .controlMerge, radius: radius, context: context)
        }
    }

    @MemberwiseInit(.public) public struct MergedContent: DrawnEffect {
        public var regions: [SurfaceRegion]
        public var radius: CGFloat = 10
        public var rim: MergeRim = MergeRim()

        public var authoredColors: Set<Color> { [rim.color] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let records = regions.filter(\.isDrawable).prefix(mostRegions).map { region in shader_merge_region(region: region.record(isRTL: context.isRTL), fill: .zero) }
            return rim.draw(records, function: .contentMerge, radius: radius, context: context)
        }
    }

    // --- [LIGHTS]

    @MemberwiseInit(.public) public struct PointerLight: DrawnEffect {
        public var pointer: Pointer
        public var radius: CGFloat = 120
        public var color: Color = .white
        public var borderWidth: CGFloat = 1
        public var cornerRadius: CGFloat = 12
        public var fillIntensity: CGFloat = 0.12
        public var falloffPower: CGFloat = 1

        public var authoredColors: Set<Color> { [color] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = EffectsLayout.shader_pointer_light(
                color: context.resolveLinearSRGB(color), radii: SIMD4(repeating: positive(cornerRadius)), position: SIMD2(Float(pointer.position.x), Float(pointer.position.y)),
                radius: Float(max(context.pixelLength, radius)), presence: unit(pointer.presence), border: positive(borderWidth), fill: unit(fillIntensity),
                falloff: max(.leastNormalMagnitude, positive(falloffPower)))
            return EffectDraw(InterfaceFunction.pointerLight, record)
        }
    }

    @MemberwiseInit(.public) public struct Spotlight: DrawnEffect {
        public var regions: [SurfaceRegion]
        public var dim: Color = .black.opacity(0.6)
        public var feather: CGFloat = 14
        public var rim: Color = .clear
        public var rimWidth: CGFloat = 0
        public var desaturation: CGFloat = 0
        public var source: SpotlightSource = .color
        public var falloffPower: CGFloat = 1
        public var pointer: Pointer? = nil

        public var authoredColors: Set<Color> { [dim, rim] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let offset = pointer?.position ?? .zero
            let lit = regions.filter(\.isDrawable).prefix(mostRegions).map { region in region.record(isRTL: context.isRTL, offset: offset) }
            let presence = unit(pointer?.presence ?? 1)
            let attenuation = SIMD4<Float>(1, 1, 1, presence)
            let record = EffectsLayout.shader_spotlight(
                dim: context.resolveLinearSRGB(dim) * attenuation, rim_color: context.resolveLinearSRGB(rim) * attenuation, feather: positive(feather), rim: positive(rimWidth),
                desaturation: unit(desaturation) * presence, falloff: max(.leastNormalMagnitude, positive(falloffPower)), regions: UInt32(lit.count))
            let function: InterfaceFunction = source == .color ? .spotlightColor : .spotlight
            return EffectDraw(function, record, payload: Data(elements: lit))
        }
    }

    @MemberwiseInit(.public) public struct ContrastVeil: DrawnEffect {
        public var text: Color
        public var ratio: CGFloat = 4.5
        public var limit: CGFloat = 1
        public var softness: CGFloat = 0.02
        public var blurRadius: CGFloat = 4
        public var luminance: Image? = nil
        public var historyWeight: CGFloat = 0
        public var centerShare: CGFloat = 0.4

        public var authoredColors: Set<Color> { [text] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let reach = !context.reduceTransparency && luminance == nil && centerShare < 1 ? max(0, blurRadius) : 0
            let ink = context.resolveLinearSRGB(text)
            let luma = simd_dot(SIMD3(ink.x, ink.y, ink.z), Gamut.sRGB.luminanceWeights)
            let offset: Float = 0.05
            let level = max(0, luma) + offset
            let share = Float(max(1, ratio))
            let pole: Float = level * level >= offset * (1 + offset) ? 0 : 1
            let record = EffectsLayout.shader_contrast_veil(
                dark: level / share - offset, light: level * share - offset, pole: pole, limit: unit(limit), softness: positive(softness), blur: Float(reach), history: unit(historyWeight),
                center: unit(centerShare), mapped: luminance == nil ? 0 : 1)
            return EffectDraw(InterfaceFunction.contrastVeil, record, images: [luminance], reach: CGSize(width: reach, height: reach))
        }
    }

    // --- [INDICATORS]

    @MemberwiseInit(.public) public struct SelectionOutline: DrawnEffect {
        public var distance: Image
        public var range: CGFloat
        public var style: SelectionAnts = SelectionAnts()
        public var phase: CGFloat = 0

        public var drivers: EffectDriver { style.speed != 0 ? .clock : [] }
        public var authoredColors: Set<Color> { [style.first, style.second] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            EffectDraw(InterfaceFunction.selectionAnts, style.record(phase: phase, pixel: context.pixelLength, distance: .normalized(range: range), context: context), images: [distance])
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            switch image {
            case let measured?: try style.encode(distance: measured, into: destination, graph: &graph, encoding: .normalized(range: range), over: source, phase: phase, context: context)
            case nil: throw .unmet(.requiredInput)
            }
        }
    }

    @MemberwiseInit(.public) public struct VoiceOrb: DrawnEffect {
        public var activity: VoiceOrbActivity
        public var listening: Color = .cyan
        public var thinking: Color = .indigo
        public var speaking: Color = .mint
        public var rim: CGFloat = 8
        public var noiseFrequency: CGFloat = 2
        public var turbulence: CGFloat = 1
        public var emission: CGFloat = 1
        public var seed: UInt32 = 71
        public var appearance: VoiceOrbAppearance = VoiceOrbAppearance()

        public var authoredColors: Set<Color> { [listening, thinking, speaking, appearance.ribbon, appearance.highlight] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let mix = SIMD3<Float>(activity.mix)
            let color: SIMD4<Float> = context.resolveLinearSRGB(listening) * mix.x + context.resolveLinearSRGB(thinking) * mix.y + context.resolveLinearSRGB(speaking) * mix.z
            let origin = appearance.highlightPosition
            let glint = MaterialLighting.Light(
                direction: SIMD3(Float(2 * origin.x - 1), Float(2 * origin.y - 1), 1), intensity: max(0, appearance.highlightGain), color: appearance.highlight, angularRadius: 0.1)
            let skin = MaterialLighting(roughness: pow(2 / (max(1, appearance.gloss) + 2), 0.25), lights: [glint])
            let room = skin.illumination(in: context)
            var record = EffectsLayout.shader_voice_orb()
            (record.color, record.ribbon, record.room) = (color, context.resolveLinearSRGB(appearance.ribbon), room.record)
            (record.bands, record.level) = (packed_float3(SIMD3<Float>(activity.bands)), Float(activity.level))
            record.opacity = SIMD2(appearance.opacity.lowerBound, appearance.opacity.upperBound)
            (record.index, record.agitation) = (max(1, appearance.refractiveIndex), mix.y)
            record.phase = Float(activity.phase.truncatingRemainder(dividingBy: 1))
            (record.rim, record.frequency, record.turbulence, record.emission) = (positive(rim), positive(noiseFrequency), positive(turbulence), positive(emission))
            (record.ribbon_gain, record.halo_gain) = (max(0, appearance.ribbonGain), max(0, appearance.haloGain))
            (record.resting, record.haze, record.sheet) = (max(0, appearance.resting), max(0, appearance.haze), max(0, appearance.sheet))
            (record.swirl, record.depth, record.seed) = (appearance.swirl, max(0, appearance.depth), seed)
            return EffectDraw(InterfaceFunction.voiceOrb, record, payload: room.lamps)
        }
    }

    @MemberwiseInit(.public) public struct PixelLoupe: DrawnEffect {
        public var center: CGPoint
        public var zoom: CGFloat
        public var region: SurfaceRegion? = nil
        public var marked: SIMD2<Int32> = .zero
        public var grid: Color = .black.opacity(0.5)
        public var mark: Color = .white

        public var gridZoom: ClosedRange<Float> = 5...7

        public var authoredColors: Set<Color> { [grid, mark] }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let region = region ?? .whole(size, in: context)
            let zoom = zoom.isFinite ? max(1, zoom) : 1
            let anchor = CGPoint(x: region.frame.midX, y: region.frame.midY)
            let read = CGPoint(x: center.x.isFinite ? center.x : anchor.x, y: center.y.isFinite ? center.y : anchor.y)
            let inset = 1 - 1 / zoom
            let reach = CGSize(
                width: abs(read.x - anchor.x) + region.frame.width / 2 * inset + context.pixelLength, height: abs(read.y - anchor.y) + region.frame.height / 2 * inset + context.pixelLength)
            let record = EffectsLayout.shader_pixel_loupe(
                region: region.record(isRTL: context.isRTL), grid: context.resolveLinearSRGB(grid), mark: context.resolveLinearSRGB(mark), center: SIMD2(Float(read.x), Float(read.y)),
                anchor: SIMD2(Float(anchor.x), Float(anchor.y)), marked: SIMD2<Float>(marked), onset: SIMD2(gridZoom.lowerBound, gridZoom.upperBound), zoom: Float(zoom))
            return EffectDraw(InterfaceFunction.pixelLoupe, record, reach: reach)
        }
    }

    @MemberwiseInit(.public) public struct LiquidLevel: DrawnEffect {
        public var level: CGFloat
        public var tilt: CGFloat = 0
        public var amplitude: CGFloat = 4
        public var phase: Double? = nil
        public var top: Color = .cyan
        public var bottom: Color = .blue
        public var rim: Color = .white.opacity(0.55)
        public var region: SurfaceRegion? = nil
        public var meniscus: CGFloat = 2
        public var waveCount: SIMD2<Float> = SIMD2(1.65, 2.8)
        public var waveRate: SIMD2<Double> = SIMD2(1, -0.7)
        public var noise: CGFloat = 0.16
        public var seed: UInt32 = 0
        public var backWaveRate: SIMD2<Double>? = nil
        public var backWave: SIMD2<Float> = SIMD2(0.85, 0.42)
        public var crest: CGFloat = 0.4

        public var drivers: EffectDriver { phase == nil && level > 0 && level < 1 && amplitude > 0 && (waveRate != .zero || (backWaveRate ?? .zero) != .zero) ? .clock : [] }
        public var authoredColors: Set<Color> { [top, bottom, rim] }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let time = phase ?? context.time
            func turns(_ rate: SIMD2<Double>) -> SIMD2<Float> {
                let angle = rate * time
                return SIMD2(Float(angle.x.truncatingRemainder(dividingBy: 1)), Float(angle.y.truncatingRemainder(dividingBy: 1)))
            }
            var record = shader_liquid_level()
            record.region = (region ?? .whole(size, in: context)).record(isRTL: context.isRTL)
            (record.top, record.bottom, record.rim) = (context.resolveLinearSRGB(top), context.resolveLinearSRGB(bottom), context.resolveLinearSRGB(rim))
            (record.waves, record.phase, record.back_phase) = (waveCount, turns(waveRate), turns(backWaveRate ?? -0.72 * waveRate))
            (record.back, record.value, record.tilt) = (backWave, unit(level), Float(tilt))
            (record.amplitude, record.meniscus, record.noise) = (positive(amplitude), positive(meniscus), positive(noise))
            (record.crest, record.seed) = (unit(crest), seed)
            return EffectDraw(InterfaceFunction.liquidLevel, record)
        }
    }

    @MemberwiseInit(.public) public struct HoldFill: DrawnEffect {
        public var progress: CGFloat
        public var press: CGPoint
        public var region: SurfaceRegion? = nil
        public var fill: Color = .accentColor
        public var rim: Color = .white
        public var edgeWidth: CGFloat = 1.5
        public var wake: CGFloat? = nil
        public var wakeShare: CGFloat = 0.28

        public var authoredColors: Set<Color> { [fill, rim] }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let region = region ?? .whole(size, in: context)
            let frame = region.frame
            let held = progress.isFinite ? min(max(progress, 0), 1) : 0
            let pressed = CGPoint(x: press.x.isFinite ? press.x : frame.midX, y: press.y.isFinite ? press.y : frame.midY)
            let point = CGPoint(x: min(max(pressed.x, frame.minX), frame.maxX), y: min(max(pressed.y, frame.minY), frame.maxY))
            let radius = held > 0 && held < 1 && region.isDrawable ? region.fillRadius(from: point, progress: held, isRTL: context.isRTL) : 0
            let record = EffectsLayout.shader_hold_fill(
                region: region.record(isRTL: context.isRTL), fill: context.resolveLinearSRGB(fill), rim: context.resolveLinearSRGB(rim), press: SIMD2(Float(point.x), Float(point.y)),
                progress: Float(held), radius: Float(radius), edge: positive(edgeWidth), wake: SIMD2(positive(wake ?? max(5 * edgeWidth, 6 * context.pixelLength)), unit(wakeShare)))
            return EffectDraw(InterfaceFunction.holdFill, record)
        }
    }

    @MemberwiseInit(.public) public struct ScanReveal: DrawnEffect {
        public var progress: CGFloat
        public var analysis: Image
        public var angle: Angle = .zero
        public var bandWidth: CGFloat = 18
        public var color: Color = .cyan
        public var gridSpacing: CGFloat = 16
        public var decay: CGFloat = 80
        public var bandFeather: CGFloat = 0.25
        public var regionTint: Color? = nil
        public var regionOpacity: CGFloat = 0.35
        public var gridOpacity: CGFloat = 0.3
        public var base: CGFloat = 0.2
        public var fade: CGFloat = 0.08

        public var authoredColors: Set<Color> { .stated(color, regionTint) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let pixel = context.pixelLength
            let region = context.resolveLinearSRGB(regionTint ?? color)
            let record = EffectsLayout.shader_scan_reveal(
                color: context.resolveLinearSRGB(color), tint: SIMD4(region.x, region.y, region.z, region.w * unit(regionOpacity)), axis: angle.direction, progress: unit(progress),
                width: Float(max(pixel, bandWidth)), grid: Float(max(pixel, gridSpacing)), decay: Float(max(pixel, decay)), feather: unit(bandFeather), guides: unit(gridOpacity), base: unit(base),
                fade: unit(fade))
            return EffectDraw(InterfaceFunction.scanReveal, record, images: [analysis])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func unit(_ value: CGFloat) -> Float { Float(min(max(0, value), 1)) }

private func positive(_ value: CGFloat) -> Float { Float(max(0, value)) }

extension InterfaceEffect.MergeRim {
    fileprivate func draw(_ regions: [shader_merge_region], function: InterfaceFunction, radius: CGFloat, context: EffectContext) -> EffectDraw {
        let radius = max(0, radius)
        let pixel = context.pixelLength
        let support = radius * log(CGFloat(max(1, regions.count)) / CGFloat(Float16.ulpOfOne))
        let reach = function == .contentMerge ? support + max(width, pixel) + pixel : 0
        let edge = SIMD2(Float(cos(light.radians)), Float(sin(light.radians)))
        let lamp = MaterialLighting.Light(direction: SIMD3(edge.x, edge.y, 1), intensity: .pi * unit(lightShare))
        let room = MaterialLighting(roughness: 0.4, environment: 0, lights: [lamp]).illumination(in: context)
        let record = EffectsLayout.shader_control_merge(
            rim_color: context.resolveLinearSRGB(color), room: room.record, radius: Float(radius), rim: positive(width), reach: Float(reach),
            relief: relief.map(positive) ?? Float(radius) * unit(lightShare), index: max(1, refractiveIndex), support: Float(support), regions: UInt32(regions.count))
        return EffectDraw(function, record, payload: Data(elements: regions) + room.lamps, reach: CGSize(width: reach, height: reach))
    }
}

extension VisualEffect {
    public func pointerLight(_ light: InterfaceEffect.PointerLight, in space: NamedCoordinateSpace, proxy: GeometryProxy, context: EffectContext = .idle) -> some VisualEffect {
        let origin = proxy.frame(in: space).origin
        let position = CGPoint(x: light.pointer.position.x - origin.x, y: light.pointer.position.y - origin.y)
        return surfaceEffect(light.with { local in local.pointer.position = position }, in: proxy, context: context)
    }
}
