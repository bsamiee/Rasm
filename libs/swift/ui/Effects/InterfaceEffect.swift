public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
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

    var readsImage: Bool {
        switch self {
        case .mappedContrastVeil, .selectionAnts, .scanReveal: true
        case .controlMerge, .contentMerge, .pointerLight, .contrastVeil, .spotlight, .layerSpotlight, .voiceOrb, .pixelLoupe, .liquidLevel, .holdFill: false
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SurfaceRegion: Equatable, Sendable {
    public let frame: CGRect
    public let radii: RectangleCornerRadii

    public init(_ frame: CGRect, radii: RectangleCornerRadii = .init()) {
        self.frame = frame.standardized
        self.radii = radii
    }

    public init(_ frame: CGRect, radius: CGFloat) { self.init(frame, radii: .init(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius)) }

    private func corners(isRTL: Bool) -> SIMD4<Float> {
        let normal = SIMD4(Float(radii.topLeading), Float(radii.topTrailing), Float(radii.bottomLeading), Float(radii.bottomTrailing))
        return isRTL ? SIMD4(normal.y, normal.x, normal.w, normal.z) : normal
    }

    fileprivate func record(isRTL: Bool) -> RegionRecord { RegionRecord(rectangle: SIMD4(Float(frame.minX), Float(frame.minY), Float(frame.width), Float(frame.height)), radii: corners(isRTL: isRTL)) }

    fileprivate var isDrawable: Bool { !frame.isEmpty && !frame.isInfinite && frame.minX.isFinite && frame.minY.isFinite && frame.width.isFinite && frame.height.isFinite }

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
        try output.validateField(inputs: [distance, source].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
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

    public func advancing(by elapsed: Double, toward state: State, level target: Double, bands targetBands: SIMD3<Double>, response: Double = 0.12) -> Self {
        let elapsed = max(0, elapsed)
        let blend = 1 - exp(-elapsed / max(0.001, response))
        let level = level + (min(max(0, target), 1) - level) * blend
        let bands = bands + (targetBands - bands) * blend
        let mix = mix + (state.mix - mix) * blend
        let phase = phase + elapsed * (0.24 + 0.95 * (self.level + level) / 2 + 0.50 * mix.z)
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
        public init(at position: CGPoint, presence: CGFloat = 1) {
            self.position = position
            self.presence = min(max(presence, 0), 1)
        }

        public func advancing(toward position: CGPoint?, by elapsed: Double, duration: Double = 0.15) -> Self {
            let target: CGFloat = position == nil ? 0 : 1
            let amount = CGFloat(min(1, max(0, elapsed) / max(0.001, duration)))
            let next = target > presence ? min(target, presence + amount) : max(target, presence - amount)
            return Self(at: position ?? self.position, presence: next)
        }
    }

    public enum SpotlightSource: Equatable, Sendable {
        case color
        case layer
    }

    case controlMerge([MergeRegion], radius: CGFloat = 10, fill: Color = .clear, rim: Color = .clear, rimWidth: CGFloat = 0)
    case mergedContent([SurfaceRegion], radius: CGFloat = 10, rim: Color = .clear, rimWidth: CGFloat = 0)
    case pointerLight(Pointer, radius: CGFloat = 120, color: Color = .white, borderWidth: CGFloat = 1, cornerRadius: CGFloat = 12, fillIntensity: CGFloat = 0.12)
    case contrastVeil(text: Color, ratio: CGFloat = 4.5, limit: CGFloat = 1, softness: CGFloat = 0.02, blurRadius: CGFloat = 4, luminance: Image? = nil, historyWeight: CGFloat = 0)
    case spotlight([SurfaceRegion], dim: Color = .black.opacity(0.6), feather: CGFloat = 14, rim: Color = .clear, rimWidth: CGFloat = 0, desaturation: CGFloat = 0, source: SpotlightSource = .color)
    case selectionAnts(distance: Image, range: CGFloat, style: SelectionAnts = SelectionAnts(), phase: CGFloat = 0)
    case voiceOrb(VoiceOrbActivity, listening: Color = .cyan, thinking: Color = .indigo, speaking: Color = .mint, rim: CGFloat = 8)
    case pixelLoupe(center: CGPoint, zoom: CGFloat, region: SurfaceRegion? = nil, marked: SIMD2<Int32> = .zero, grid: Color = .black.opacity(0.5), mark: Color = .white)
    case liquidLevel(
        value: CGFloat, tilt: CGFloat = 0, amplitude: CGFloat = 4, phase: Double? = nil, top: Color = .cyan, bottom: Color = .blue, rim: Color = .white.opacity(0.55), region: SurfaceRegion? = nil,
        meniscus: CGFloat = 2)
    case holdFill(progress: CGFloat, press: CGPoint, region: SurfaceRegion? = nil, fill: Color = .accentColor, rim: Color = .white, edgeWidth: CGFloat = 1.5)
    case scanReveal(progress: CGFloat, angle: Angle = .zero, bandWidth: CGFloat = 18, analysis: Image, color: Color = .cyan, gridSpacing: CGFloat = 16, decay: CGFloat = 80)

    public var drivers: EffectDriver {
        switch self {
        case .selectionAnts(_, _, let style, _) where style.speed != 0: .clock
        case .liquidLevel(let value, _, let amplitude, nil, _, _, _, _, _) where value > 0 && value < 1 && amplitude != 0: .clock
        case .controlMerge, .mergedContent, .pointerLight, .contrastVeil, .spotlight, .selectionAnts, .voiceOrb, .pixelLoupe, .liquidLevel, .holdFill, .scanReveal: []
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .controlMerge(let regions, _, let fill, let rim, _): Set(regions.compactMap(\.fill)).union([fill, rim])
        case .mergedContent(_, _, let rim, _): [rim]
        case .pointerLight(_, _, let color, _, _, _), .scanReveal(_, _, _, _, let color, _, _): [color]
        case .contrastVeil(let text, _, _, _, _, _, _): [text]
        case .spotlight(_, let dim, _, let rim, _, _, _): [dim, rim]
        case .selectionAnts(_, _, let style, _): [style.first, style.second]
        case .voiceOrb(_, let first, let second, let third, _), .liquidLevel(_, _, _, _, let first, let second, let third, _, _): [first, second, third]
        case .pixelLoupe(_, _, _, _, let first, let second), .holdFill(_, _, _, let first, let second, _): [first, second]
        }
    }

    // --- [DRAWING]

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let pixel = context.pixelLength
        let fallback = SurfaceRegion(CGRect(origin: .zero, size: size), radius: CGFloat(context.theme.cornerRadius))
        let color = context.resolveLinearSRGB
        let unit: (CGFloat) -> Float = { value in Float(min(max(0, value), 1)) }
        let positive: (CGFloat) -> Float = { value in Float(max(0, value)) }
        let resolved: (SurfaceRegion) -> RegionRecord = { region in region.record(isRTL: context.isRTL) }
        switch self {
        case .controlMerge(let regions, let radius, let fill, let rim, let width):
            let merged = regions.filter(\.shape.isDrawable).prefix(16).map { region in MergeRegionRecord(region: resolved(region.shape), fill: color(region.fill ?? fill)) }
            let record = ControlMergeRecord(rimColor: color(rim), radius: positive(radius), rim: positive(width), reach: 0, regions: UInt32(merged.count))
            return EffectDraw(InterfaceFunction.controlMerge, record, payload: Data(elements: merged))
        case .mergedContent(let regions, let radius, let rim, let width):
            let merged = regions.filter(\.isDrawable).prefix(16).map { region in MergeRegionRecord(region: resolved(region), fill: .zero) }
            let radius = max(0, radius)
            let reach = radius * (log(Double(max(1, merged.count))) + log(4_000)) + max(width, pixel) + pixel
            let record = ControlMergeRecord(rimColor: color(rim), radius: Float(radius), rim: positive(width), reach: Float(reach), regions: UInt32(merged.count))
            return EffectDraw(InterfaceFunction.contentMerge, record, payload: Data(elements: merged), reach: CGSize(width: reach, height: reach))
        case .pointerLight(let light, let radius, let tint, let borderWidth, let cornerRadius, let intensity):
            let record = PointerLightRecord(
                color: color(tint), radii: SIMD4(repeating: positive(cornerRadius)), position: SIMD2(Float(light.position.x), Float(light.position.y)), radius: Float(max(pixel, radius)),
                presence: Float(light.presence), border: positive(borderWidth), fill: unit(intensity))
            return EffectDraw(InterfaceFunction.pointerLight, record)
        case .contrastVeil(let text, let ratio, let limit, let softness, let blur, let luminance, let history):
            let reach = luminance == nil ? max(pixel, blur * budget.sampleScale) : 0
            let ink = color(text)
            let record = ContrastVeilRecord(
                text: max(0, 0.2126 * ink.x + 0.7152 * ink.y + 0.0722 * ink.z), ratio: Float(max(1, ratio)), limit: unit(limit), softness: positive(softness), blur: Float(reach),
                history: unit(history))
            return EffectDraw(luminance == nil ? InterfaceFunction.contrastVeil : .mappedContrastVeil, record, image: luminance, reach: CGSize(width: reach, height: reach))
        case .spotlight(let regions, let dim, let feather, let rim, let width, let desaturation, let source):
            let lit = regions.filter(\.isDrawable).map(resolved)
            let record = SpotlightRecord(dim: color(dim), rimColor: color(rim), feather: positive(feather), rim: positive(width), desaturation: unit(desaturation), regions: UInt32(lit.count))
            let function: InterfaceFunction =
                switch source {
                case .color: .spotlight
                case .layer: .layerSpotlight
                }
            return EffectDraw(function, record, payload: Data(elements: lit))
        case .selectionAnts(let distance, let range, let style, let phase):
            return EffectDraw(InterfaceFunction.selectionAnts, style.record(phase: phase, pixel: pixel, distance: .normalized(range: range), context: context), image: distance)
        case .voiceOrb(let state, let listening, let thinking, let speaking, let rim):
            let mix = SIMD3<Float>(state.mix)
            let record = VoiceOrbRecord(
                color: color(listening) * mix.x + color(thinking) * mix.y + color(speaking) * mix.z, bands: SIMD4(SIMD3<Float>(state.bands), 0), agitation: mix.y, phase: Float(state.phase),
                level: Float(state.level), rim: positive(rim))
            return EffectDraw(InterfaceFunction.voiceOrb, record)
        case .pixelLoupe(let center, let magnification, let region, let marked, let grid, let mark):
            let region = region ?? fallback
            let zoom = max(1, magnification)
            let anchor = CGPoint(x: region.frame.midX, y: region.frame.midY)
            let reach = CGSize(width: abs(center.x - anchor.x) + region.frame.width / 2 * (1 - 1 / zoom) + pixel, height: abs(center.y - anchor.y) + region.frame.height / 2 * (1 - 1 / zoom) + pixel)
            let record = PixelLoupeRecord(
                region: resolved(region), grid: color(grid), mark: color(mark), center: SIMD2(Float(center.x), Float(center.y)), anchor: SIMD2(Float(anchor.x), Float(anchor.y)),
                marked: SIMD2<Float>(marked), zoom: Float(zoom))
            return EffectDraw(InterfaceFunction.pixelLoupe, record, reach: reach)
        case .liquidLevel(let value, let tilt, let amplitude, let phase, let top, let bottom, let rim, let region, let meniscus):
            let record = LiquidLevelRecord(
                region: resolved(region ?? fallback), top: color(top), bottom: color(bottom), rim: color(rim), value: unit(value), tilt: Float(tilt), amplitude: positive(amplitude),
                phase: Float(phase ?? context.time), meniscus: positive(meniscus))
            return EffectDraw(InterfaceFunction.liquidLevel, record)
        case .holdFill(let progress, let press, let region, let fill, let rim, let edgeWidth):
            let region = region ?? fallback
            let held = min(max(progress, 0), 1)
            let point = CGPoint(x: min(max(press.x, region.frame.minX), region.frame.maxX), y: min(max(press.y, region.frame.minY), region.frame.maxY))
            let radius = held > 0 && held < 1 && region.isDrawable ? region.fillRadius(from: point, progress: held, isRTL: context.isRTL) : 0
            let record = HoldFillRecord(
                region: resolved(region), fill: color(fill), rim: color(rim), press: SIMD2(Float(point.x), Float(point.y)), progress: Float(held), radius: Float(radius), edge: positive(edgeWidth))
            return EffectDraw(InterfaceFunction.holdFill, record)
        case .scanReveal(let progress, let angle, let width, let analysis, let tint, let grid, let decay):
            let record = ScanRevealRecord(
                color: color(tint), axis: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), progress: unit(progress), width: Float(max(pixel, width)), grid: Float(max(pixel, grid)),
                decay: Float(max(pixel, decay)))
            return EffectDraw(InterfaceFunction.scanReveal, record, image: analysis)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VisualEffect {
    public func pointerLight(
        at pointer: InterfaceEffect.Pointer, in space: NamedCoordinateSpace, proxy: GeometryProxy, radius: CGFloat = 120, color: Color = .white, borderWidth: CGFloat = 1, cornerRadius: CGFloat = 12,
        fillIntensity: CGFloat = 0.12, context: EffectContext = .idle
    ) -> some VisualEffect {
        let origin = proxy.frame(in: space).origin
        let local = InterfaceEffect.Pointer(at: CGPoint(x: pointer.position.x - origin.x, y: pointer.position.y - origin.y), presence: pointer.presence)
        return surfaceEffect(
            InterfaceEffect.pointerLight(local, radius: radius, color: color, borderWidth: borderWidth, cornerRadius: cornerRadius, fillIntensity: fillIntensity), in: proxy, context: context)
    }
}
