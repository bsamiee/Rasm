internal import Algorithms
internal import AppKit
internal import Color
internal import Containers
public import CoreGraphics
internal import Desktop
internal import EffectsLayout
internal import Foundation
internal import Imaging
public import Interface
internal import MemberwiseInit
public import QuartzCore
public import SwiftUI
internal import Vector
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class RegionLineLayer {
    @MemberwiseInit(.public) public struct Sampling: Equatable, Sendable {
        public var flatteningToleranceInPixels: CGFloat = 0.25
        public var maximumSweepTurns: Float = 8
        public var maximumStops: Int = 1 << 16
    }

    public struct Drawing: Equatable, Sendable {
        public let size: CGSize
        fileprivate let region: CGRect
        fileprivate let strands: [RegionStrand]
        fileprivate let scale: CGFloat
        fileprivate let frameRate: CAFrameRateRange?

        public init?(
            _ styles: [LayerStyle], in size: CGSize, along outline: some InsettableShape, over region: CGRect, context: EffectContext, frameRate: ClosedRange<Float>? = nil,
            activity: RenderActivity = .active, sampling: Sampling = .init()
        ) {
            let moves = !activity.isPaused && !context.reduceHighlightingEffects && styles.contains { style in style.drivers.contains(.clock) }
            let rate: CAFrameRateRange? =
                switch frameRate {
                case let range? where moves && range.upperBound.isFinite && range.upperBound > 0:
                    CAFrameRateRange(minimum: max(0, range.lowerBound), maximum: range.upperBound, preferred: range.upperBound).limited(
                        to: activity.effectiveHz.map { hz in Float(hz) } ?? range.upperBound)
                case .some, nil: nil
                }
            let rows = styles.lowered(in: rate == nil ? context : context.still)
            let scale = 1 / context.pixelLength
            switch (rows.failures.first, rows.limits.first) {
            case (nil, nil) where region.isFiniteNonEmpty && size.isPositiveFinite && scale.isFinite && scale > 0:
                let transform = outline.layoutDirectionBehavior.transform(in: region, for: context.isRTL ? .rightToLeft : .leftToRight)
                let visible = zip(styles, rows.styles).filter { _, row in row.color.w > 0 }
                let drawn = visible.compactMap { style, row in
                    RegionStrand(style, row, of: rows, over: region, in: size, context: context, sampling: sampling) { inset in outline.inset(by: inset).path(in: region).applying(transform) }
                }
                switch drawn.count {
                case visible.count: (self.size, self.region, self.scale, self.frameRate, strands) = (size, region, scale, rate, drawn)
                default: return nil
                }
            default: return nil
            }
        }
    }

    private static let epoch = CACurrentMediaTime()
    private var shown: Drawing?

    public let layer = CALayer()

    public init() { layer.isGeometryFlipped = true }

    public func show(_ drawing: Drawing?) {
        switch (shown, drawing) {
        case (nil, nil): break
        case (.some, nil):
            CATransaction.withoutActions { layer.sublayers = nil }
            shown = nil
        case (let previous, let drawing?) where previous != drawing:
            CATransaction.withoutActions {
                let epoch = layer.convertTime(Self.epoch, from: nil)
                let sameGeometry = previous?.size == drawing.size && previous?.scale == drawing.scale && previous?.region == drawing.region
                var held = sameGeometry ? Array(zip(previous?.strands ?? [], layer.sublayers ?? [])) : []
                layer.sublayers = drawing.strands.map { strand in
                    let sameRate = strand.cyclesPerSecond == 0 || previous?.frameRate == drawing.frameRate
                    let index = sameRate ? held.firstIndex { item in item.0 == strand } : nil
                    return index.map { held.remove(at: $0).1 } ?? strand.layer(of: drawing, since: epoch)
                }
            }
            shown = drawing
        case (_, .some): break
        }
    }
}

private struct RegionStrand: Equatable, Sendable {
    enum Course: Equatable, Sendable {
        case even, turning
        case sweeping(cycles: Int)
        case running(tolerance: CGFloat)
    }

    let samples: Int
    let path: Path
    let line: effect_layer_line
    let cyclesPerSecond: Double
    let course: Course
    let ink: [SIMD4<Float>]
    let gamut: Gamut

    init?(_ style: LayerStyle, _ row: effect_layer_style, of rows: StyleRows, over region: CGRect, in size: CGSize, context: EffectContext, sampling: RegionLineLayer.Sampling, path: (CGFloat) -> Path)
    {
        let isPlain = row.side == .over && row.ink == .even && row.offset == .zero && row.spread == 0 && row.noise == 0 && style.curve.isEmpty && style.mode == .normal
        let drawn = row.line > 0 ? rows.lines[Int(row.line) - 1] : nil
        let samples = style.line?.samplesPerCycle ?? 0
        switch (drawn, style.line, drawn?.course(over: region, in: size, sampling: sampling, samples: samples)) {
        case (let line?, let stated?, let course?) where isPlain:
            let own = rows.colors.dropFirst(Int(line.first_color)).prefix(Int(line.color_count))
            self.path = path(-CGFloat(line.place + line.side * line.width.y / 2))
            (self.line, self.course, gamut) = (line.with { $0.first_color = 0 }, course, own.isEmpty ? .sRGB : .displayP3)
            cyclesPerSecond = style.drivers.contains(.clock) ? context.paced(stated.cyclesPerSecond) : 0
            self.samples = samples
            ink = own.isEmpty ? [row.color * SIMD4(SIMD3(repeating: row.color.w), 1)] : own.map { color in color.premultiplied(in: .extendedLinearDisplayP3) }
        default: return nil
        }
    }

    private var bands: Int { max(1, samples / 2) }
    private var shed: CGFloat { line.glow.z > 0 ? CGFloat(line.glow.x * line.glow.y * line.width.y) : 0 }

    @MainActor fileprivate func layer(of drawing: RegionLineLayer.Drawing, since epoch: CFTimeInterval) -> CALayer {
        let bounds = CGRect(origin: .zero, size: drawing.size)
        let holder = CALayer(framed: bounds, scale: drawing.scale)
        holder.mask = coverage(in: bounds, scale: drawing.scale)
        holder.sublayers = [painted(of: drawing, in: bounds, since: epoch)]
        return holder
    }

    @MainActor private func coverage(in bounds: CGRect, scale: CGFloat) -> CALayer {
        let reach = SIMD2(line.glow.x * line.width.y, line.glow.y)
        let levels = shed > 0 ? stacked(bands) { share in Double(min(line.glow.z, 1)) * share } : []
        let falling: [Double] = levels.isEmpty ? [] : (0...samples).map { step in Double(effect_layer_tube_glow(Float(shed) * Float(step) / Float(samples), reach)) }
        let glow = levels.map { band in
            let away = shed * CGFloat(falling.partitioningIndex { light in light < band.share }) / CGFloat(samples)
            return stroke(wider: away, opacity: band.opacity, in: bounds, scale: scale)
        }
        let mask = CALayer(framed: bounds, scale: scale)
        mask.sublayers = glow + [stroke(in: bounds, scale: scale)]
        (mask.shouldRasterize, mask.rasterizationScale) = (!glow.isEmpty, scale)
        return mask
    }

    @MainActor private func stroke(wider away: CGFloat = 0, opacity: Double = 1, in bounds: CGRect, scale: CGFloat) -> CAShapeLayer {
        let stroke = CAShapeLayer(framed: bounds, scale: scale)
        (stroke.path, stroke.fillColor, stroke.strokeColor) = (path.cgPath, nil, CGColor(gray: 1, alpha: 1))
        (stroke.lineWidth, stroke.opacity) = (CGFloat(line.width.y) + 2 * away, Float(opacity))
        return stroke
    }

    @MainActor private func painted(of drawing: RegionLineLayer.Drawing, in bounds: CGRect, since epoch: CFTimeInterval) -> CALayer {
        let (region, wave) = (drawing.region, line.wave)
        let middle = CGPoint(x: region.midX, y: region.midY)
        let way = cyclesPerSecond < 0 ? -wave.drift : wave.drift
        let start = wave.drift * line.phase - wave.offset
        let rate = cyclesPerSecond != 0 && cyclesPerSecond.isFinite && wave.drift != 0 ? drawing.frameRate : nil
        func play(on layer: CALayer, _ make: () -> CAPropertyAnimation) {
            switch rate {
            case let rate?:
                let motion = make()
                (motion.duration, motion.repeatCount, motion.beginTime, motion.isRemovedOnCompletion) = (1 / abs(cyclesPerSecond), .infinity, epoch, false)
                motion.preferredFrameRateRange = rate
                layer.add(motion, forKey: motion.keyPath)
            case nil: break
            }
        }
        func animate(_ keyPath: String, _ value: Any, _ layer: CALayer) {
            play(on: layer) {
                let motion = CABasicAnimation(keyPath: keyPath)
                motion.byValue = value
                return motion
            }
        }
        switch course {
        case .even:
            let paint = CALayer(framed: bounds, scale: drawing.scale)
            let colors = colors(from: start, by: way, cycles: rate == nil ? 0 : 1)
            paint.backgroundColor = colors.first
            play(on: paint) {
                let motion = CAKeyframeAnimation(keyPath: #keyPath(CALayer.backgroundColor))
                motion.values = colors
                return motion
            }
            return paint
        case .turning:
            let cone = CAGradientLayer(around: middle, over: bounds, colors: colors(from: start, by: wave.turns.x))
            animate("transform.rotation.z", -2 * Double.pi * Double(way / wave.turns.x), cone)
            return cone
        case .sweeping(let cycles):
            let (waves, heading) = (abs(wave.turns.z), CGVector(dx: CGFloat(wave.heading.x), dy: CGFloat(wave.heading.y)))
            let side = max(region.width, region.height, 1)
            let count = Float(cycles)
            let (length, turned) = (side * CGFloat(count / waves), wave.turns.z < 0 ? -count : count)
            let (sheet, stretched) = (CAGradientLayer(), CALayer())
            sheet.colors = colors(from: start - turned / 2, by: turned, cycles: cycles)
            sheet.startPoint = CGPoint(x: 0.5 - heading.dx / 2, y: 0.5 - heading.dy / 2)
            sheet.endPoint = CGPoint(x: 0.5 + heading.dx / 2, y: 0.5 + heading.dy / 2)
            (sheet.bounds, sheet.position) = (CGRect(x: 0, y: 0, width: length, height: length), CGPoint(x: side / 2, y: side / 2))
            let shift = -side * CGFloat(way / wave.turns.z)
            animate(#keyPath(CALayer.position), NSValue(point: CGPoint(x: heading.dx * shift, y: heading.dy * shift)), sheet)
            (stretched.bounds, stretched.position) = (CGRect(x: 0, y: 0, width: side, height: side), middle)
            (stretched.transform, stretched.sublayers) = (CATransform3DMakeScale(region.width / side, region.height / side, 1), [sheet])
            return stretched
        case .running(let tolerance):
            let pieces = VectorSegment.contours(of: path.cgPath.flattened(threshold: tolerance / drawing.scale)).joined().lazy.filter(\.isFinite).map(\.endpoints)
            let length = pieces.reduce(0.0) { length, piece in length + Double(simd.distance(piece.start, piece.end)) }
            let period = max(Double(wave.period) * Double(line.width.y), 1 / Double(drawing.scale))
            let count = wave.period > 0 ? max(1, (length / period).rounded()) : max(abs(Double(wave.turns.y)), 1)
            let (turn, laps) = (length / count, wave.period > 0 ? Double(way) : Double(way) / count)
            let tones = colors { share in effect_layer_line_tone(ink.span, share) * SIMD4(SIMD3(repeating: line.light.y), 1) }
            let paint = CAGradientLayer(around: middle, over: bounds, colors: tones)
            let lit = CALayer(framed: bounds.offsetBy(dx: paint.bounds.midX - middle.x, dy: paint.bounds.midY - middle.y), scale: drawing.scale)
            let from = Double(wave.drift * line.phase) * (wave.period > 0 ? count : 1) - Double(wave.offset)
            lit.sublayers = (length > 0 ? line.stretches(bands: bands) : []).map { stretch in
                let band = stroke(wider: shed, opacity: stretch.opacity, in: bounds, scale: drawing.scale)
                band.lineDashPhase = CGFloat((from - stretch.start) * turn)
                switch stretch.length {
                case ..<1:
                    band.lineDashPattern = [NSNumber(value: stretch.length * turn), NSNumber(value: (1 - stretch.length) * turn)]
                    animate(#keyPath(CAShapeLayer.lineDashPhase), laps * length, band)
                default: break
                }
                return band
            }
            paint.mask = lit
            return paint
        }
    }

    private func colors(cycles: Int = 1, _ color: (Float) -> SIMD4<Float>) -> [CGColor] {
        let steps = cycles * samples
        return (0...steps).map { step in
            let color = color(Float(step) / Float(max(1, steps)))
            return PerceptualColor(gamut: gamut, linear: SIMD3(Double(color.x), Double(color.y), Double(color.z)), alpha: Double(color.w)).cgColor
        }
    }

    private func colors(from first: Float, by span: Float, cycles: Int = 1) -> [CGColor] { colors(cycles: cycles) { share in effect_layer_line_shown(line, ink.span, first + span * share) } }
}

private struct LineLayerView: NSViewRepresentable {
    final class Host: NSView {
        let line = RegionLineLayer()

        override func hitTest(_: NSPoint) -> NSView? { nil }
    }

    let drawing: RegionLineLayer.Drawing

    func makeNSView(context _: Context) -> Host {
        let view = Host(frame: .zero)
        view.layer = view.line.layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: Host, context _: Context) { view.line.show(drawing) }

    static func dismantleNSView(_ view: Host, coordinator _: Void) { view.line.show(nil) }
}

private struct OutlinedLines<Outline: InsettableShape>: ViewModifier {
    @Environment(\.self) private var environment

    var policy = EffectPolicy()
    let styles: [LayerStyle]
    let outline: Outline
    let frameRate: ClosedRange<Float>
    let isActive: Bool
    let sampling: RegionLineLayer.Sampling

    func body(content: Content) -> some View {
        content.overlay { isActive ? GeometryReader { proxy in lines(over: CGRect(origin: .zero, size: proxy.size)) }.allowsHitTesting(false).accessibilityHidden(true) : nil }
    }

    @ContentBuilder private func lines(over bounds: CGRect) -> some View {
        let moves = policy.motion.permitsMotion && environment.accessibilityPlayAnimatedImages && !environment.accessibilityDimFlashingLights && !environment.accessibilityReduceHighlightingEffects
        let held = policy.heldTime ?? (moves ? nil : 0)
        let drawing =
            sampling == RegionLineLayer.Sampling()
            ? nil
            : RegionLineLayer.Drawing(
                styles, in: bounds.size, along: outline, over: bounds,
                context: EffectContext(resolving: environment, authoredColors: styles.flatMap(\.colors), time: held ?? 0).with { context in context.headroom = policy.headroom },
                frameRate: held == nil ? frameRate : nil, activity: policy.budget.activity, sampling: sampling)
        switch drawing {
        case let drawing?: LineLayerView(drawing: drawing)
        case nil:
            let transform = outline.layoutDirectionBehavior.transform(in: bounds, for: environment.layoutDirection)
            let path = outline.path(in: bounds).applying(transform)
            let cadence = Int(exactly: frameRate.upperBound.rounded(.down)).map { hz in hz > 0 ? RenderActivity.throttled(hz: hz) : .paused } ?? .paused
            Color.clear.surfaceEffect(LayerBody(outline: .path(path), surface: nil, styles: styles)).environment(\.effectTime, held).renderActivity(cadence)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func stacked(_ count: Int, _ shown: (Double) -> Double) -> [(share: Double, opacity: Double)] {
    (1...count).map { band in
        let (below, held) = (shown(Double(band - 1) / Double(count)), shown(Double(band) / Double(count)))
        return (share: (Double(band) - 0.5) / Double(count), opacity: below < 1 ? (held - below) / (1 - below) : 0)
    }
}

extension effect_layer_line {
    fileprivate func course(over region: CGRect, in size: CGSize, sampling: RegionLineLayer.Sampling, samples: Int) -> RegionStrand.Course? {
        let isWhole = part.y <= 0 || part.y >= 1
        let isEven = wave.bend == 0 && wave.turns.w == 0 && wave.turns.y >= 0
        let isDrawn = isEven && tube == 0 && corner.x == 0 && width.x == width.y && width.y.isFinite && width.y > 0 && across.z <= 0 && isWhole && samples > 0 && samples < sampling.maximumStops
        let brightens = wave.split == 0 && light.x == light.y && opacity.x <= opacity.y && (standing == 1 || color_count <= 1)
        switch (isDrawn, wave.turns.x != 0, wave.turns.y != 0 || wave.period > 0, wave.turns.z != 0) {
        case (true, false, false, false) where standing == 0: return .even
        case (true, true, false, false) where standing == 0: return .turning
        case (true, false, false, true) where standing == 0 && abs(wave.turns.z) <= sampling.maximumSweepTurns:
            let beyond = max(size.width / max(region.width, 1), size.height / max(region.height, 1))
            let swept = Float(beyond) * (abs(wave.heading.x) + abs(wave.heading.y)) * abs(wave.turns.z) + 2 * abs(wave.drift)
            return Int(exactly: swept.rounded(.up)).flatMap { cycles in cycles > 0 && cycles <= (sampling.maximumStops - 1) / samples ? .sweeping(cycles: cycles) : nil }
        case (true, false, true, false) where brightens && sampling.flatteningToleranceInPixels.isFinite && sampling.flatteningToleranceInPixels > 0:
            return .running(tolerance: sampling.flatteningToleranceInPixels)
        default: return nil
        }
    }

    func stretches(bands: Int) -> [(start: Double, length: Double, opacity: Double)] {
        let (rise, hold, fall) = (Double(wave.pulse.rise), Double(wave.pulse.hold), Double(wave.pulse.fall))
        let shown = { (share: Double) in Double(effect_layer_raised(opacity, effect_layer_raised(SIMD2(wave.trough, 1), Float(share)))) }
        let raised = stacked(rise + fall > 0 ? bands : 1, shown).map { band in
            let climbed = 0.5 + sin(asin(1 - 2 * band.share) / 3)
            return (start: -hold / 2 - rise * climbed, length: hold + (rise + fall) * climbed, opacity: band.opacity)
        }
        let whole = (start: 0.0, length: 1.0, opacity: shown(0))
        return ([whole] + raised).filter { stretch in stretch.length > 0 && stretch.opacity > 0 }
    }
}

extension CALayer {
    fileprivate convenience init(framed frame: CGRect, scale: CGFloat) {
        self.init()
        (self.frame, contentsScale) = (frame, scale)
    }
}

extension CAGradientLayer {
    fileprivate convenience init(around middle: CGPoint, over bounds: CGRect, colors: [CGColor]) {
        self.init()
        let side = 2 * hypot(bounds.width, bounds.height)
        (type, startPoint, endPoint) = (.conic, CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 0.5))
        (self.bounds, position, self.colors) = (CGRect(x: 0, y: 0, width: side, height: side), middle, colors)
    }
}

extension View {
    public func overlay(
        _ styles: LayerStyle..., along outline: some InsettableShape, frameRate: ClosedRange<Float> = 30...60, isActive: Bool = true, sampling: RegionLineLayer.Sampling = .init()
    ) -> some View { modifier(OutlinedLines(styles: styles, outline: outline, frameRate: frameRate, isActive: isActive, sampling: sampling)) }
}
