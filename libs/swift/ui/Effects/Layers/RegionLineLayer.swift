internal import Algorithms
internal import AppKit
internal import Color
internal import Containers
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
public import Interface
public import QuartzCore
internal import Rendering
public import SwiftUI
internal import Vector
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class RegionLineLayer {
    public struct Drawing: Equatable, Sendable {
        public let size: CGSize
        fileprivate let region: CGRect
        fileprivate let strands: [RegionStrand]
        fileprivate let scale: CGFloat
        fileprivate let frameRate: CAFrameRateRange?

        public init?(
            _ styles: [LayerStyle], in size: CGSize, along outline: some InsettableShape, over region: CGRect, context: EffectContext, frameRate: ClosedRange<Float>? = nil,
            activity: RenderActivity = .active
        ) {
            let rate: CAFrameRateRange? =
                switch frameRate {
                case let range? where !activity.isPaused && !context.reduceHighlightingEffects && range.upperBound.isFinite && range.upperBound > 0:
                    CAFrameRateRange(minimum: max(0, range.lowerBound), maximum: range.upperBound, preferred: range.upperBound).limited(
                        to: activity.effectiveHz.map { hz in Float(hz) } ?? range.upperBound)
                case .some, nil: nil
                }
            let rows = styles.lowered(in: rate == nil ? context : context.still)
            let direction: LayoutDirection = context.isRTL ? .rightToLeft : .leftToRight
            let drawn = rows.refusals.isEmpty ? zip(styles, rows.styles).compactMap { style, row in RegionStrand(style, row, of: rows, along: outline, over: region, in: size, for: direction) } : []
            (self.size, self.region, scale, self.frameRate) = (size, region, 1 / context.pixelLength, rate)
            switch drawn.count {
            case styles.count: strands = drawn
            default: return nil
            }
        }
    }

    private static let epoch = CACurrentMediaTime()
    private var shown: Drawing?

    public let layer = CALayer()

    public init() { layer.isGeometryFlipped = true }

    public func show(_ drawing: Drawing?) {
        switch drawing {
        case shown: break
        default:
            shown = drawing
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let epoch = layer.convertTime(Self.epoch, from: nil)
            layer.sublayers = drawing.map { drawing in drawing.strands.map { strand in strand.layer(of: drawing, since: epoch) } }
            CATransaction.commit()
        }
    }
}

private struct RegionStrand: Equatable, Sendable {
    enum Course { case even, turning, sweeping, running }

    private static let mostStops = 1 << 16

    let samples: Int
    let cycles: Int
    let path: Path
    let line: effect_layer_line
    let cyclesPerSecond: Double
    let course: Course
    let ink: [SIMD4<Float>]
    let gamut: Gamut

    init?(_ style: LayerStyle, _ row: effect_layer_style, of rows: StyleRows, along outline: some InsettableShape, over region: CGRect, in size: CGSize, for direction: LayoutDirection) {
        let isPlain = row.side == .over && row.ink == .even && row.offset == .zero && row.spread == 0 && row.noise == 0 && style.curve.isEmpty && style.mode == .normal
        let drawn = row.line > 0 ? rows.lines[Int(row.line) - 1] : nil
        switch (drawn, style.line, drawn?.course, drawn?.cycles(over: region, in: size)) {
        case (let line?, let stated?, let course?, let cycles?)
        where isPlain && cycles > 0 && cycles <= (Self.mostStops - 1) / max(1, stated.samplesPerCycle) && Int(line.color_count) <= rows.colors.count - Int(line.first_color):
            let own = rows.colors.dropFirst(Int(line.first_color)).prefix(Int(line.color_count)).map(\.displayP3)
            let ink = own.isEmpty ? [row.color] : own
            path = outline.inset(by: -CGFloat(line.place + line.side * line.width.y / 2)).path(in: region).applying(outline.layoutDirectionBehavior.transform(in: region, for: direction))
            (self.line, cyclesPerSecond, self.course, gamut) = (line, stated.cyclesPerSecond, course, own.isEmpty ? .sRGB : .displayP3)
            (samples, self.cycles) = (max(1, stated.samplesPerCycle), cycles)
            self.ink = ink.map { color in color * SIMD4(color.w, color.w, color.w, 1) }
        case (_, _, _, _): return nil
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
        let falling = (0...samples).map { step in Double(effect_layer_tube_glow(Float(shed) * Float(step) / Float(samples), reach)) }
        let glow = (shed > 0 ? stacked(bands) { share in Double(min(line.glow.z, 1)) * share } : []).map { band in
            let away = shed * CGFloat(falling.partitioningIndex { light in light < band.share }) / CGFloat(samples)
            return stroke(wider: away, opacity: band.opacity, in: bounds, scale: scale)
        }
        let mask = CALayer(framed: bounds, scale: scale)
        mask.sublayers = glow + [stroke(in: bounds, scale: scale)]
        (mask.shouldRasterize, mask.rasterizationScale) = (true, scale)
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
        let animate = { [self] (keyPath: String, value: Any?, layer: CALayer) in
            let motion = CABasicAnimation(keyPath: keyPath)
            motion.byValue = value
            play(value == nil ? nil : motion, on: layer, at: drawing.frameRate, since: epoch)
        }
        switch course {
        case .even:
            let (paint, motion) = (CALayer(framed: bounds, scale: drawing.scale), CAKeyframeAnimation(keyPath: #keyPath(CALayer.backgroundColor)))
            let colors = colors(from: start, by: way)
            (paint.backgroundColor, motion.values) = (colors[0], colors)
            play(motion, on: paint, at: drawing.frameRate, since: epoch)
            return paint
        case .turning:
            let cone = CAGradientLayer(around: middle, over: bounds, colors: colors(from: start, by: wave.turns.x))
            animate("transform.rotation.z", -2 * Double.pi * Double(way / wave.turns.x), cone)
            return cone
        case .sweeping:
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
        case .running:
            let pieces = VectorSegment.contours(of: path.cgPath.flattened(threshold: 0.25 / drawing.scale)).joined().lazy.filter(\.isFinite).map(\.endpoints)
            let length = pieces.reduce(0.0) { length, piece in length + Double(simd_distance(piece.start, piece.end)) }
            let count = wave.period > 0 ? max(1, (length / Double(wave.period * line.width.y)).rounded()) : max(abs(Double(wave.turns.y)), 1)
            let (turn, laps) = (length / count, wave.period > 0 ? Double(way) : Double(way) / count)
            let tones = colors { ink, count, share in unsafe effect_layer_line_tone(ink, count, share) * SIMD4(SIMD3(repeating: line.light.y), 1) }
            let paint = CAGradientLayer(around: middle, over: bounds, colors: tones)
            let lit = CALayer(framed: bounds.offsetBy(dx: paint.bounds.midX - middle.x, dy: paint.bounds.midY - middle.y), scale: drawing.scale)
            let from = Double(wave.drift * line.phase) * (wave.period > 0 ? count : 1) - Double(wave.offset)
            lit.sublayers = (length > 0 ? line.stretches(bands: bands) : []).map { stretch in
                let (band, isDashed) = (stroke(wider: shed, opacity: stretch.opacity, in: bounds, scale: drawing.scale), stretch.length < 1)
                let dashes: [Double] = [stretch.length * turn, (1 - stretch.length) * turn]
                band.lineDashPattern = isDashed ? dashes.map { length in NSNumber(value: length) } : nil
                band.lineDashPhase = CGFloat((from - stretch.start) * turn)
                animate(#keyPath(CAShapeLayer.lineDashPhase), isDashed ? laps * length : nil, band)
                return band
            }
            paint.mask = lit
            return paint
        }
    }

    @safe private func colors(cycles: Int = 1, _ color: (_ ink: UnsafePointer<SIMD4<Float>>?, _ count: UInt32, _ share: Float) -> SIMD4<Float>) -> [CGColor] {
        let steps = cycles * samples
        return ink.withUnsafeBufferPointer { ink in
            (0...steps).map { step in
                let color = unsafe color(ink.baseAddress, UInt32(ink.count), Float(step) / Float(steps))
                return PerceptualColor(gamut: gamut, linear: SIMD3(Double(color.x), Double(color.y), Double(color.z)), alpha: Double(color.w)).cgColor
            }
        }
    }

    private func colors(from first: Float, by span: Float, cycles: Int = 1) -> [CGColor] {
        colors(cycles: cycles) { ink, count, share in unsafe effect_layer_line_shown(line, ink, count, first + span * share) }
    }

    @MainActor private func play(_ motion: CAPropertyAnimation?, on layer: CALayer, at rate: CAFrameRateRange?, since epoch: CFTimeInterval) {
        switch (motion, rate) {
        case (let motion?, let rate?) where cyclesPerSecond != 0 && cyclesPerSecond.isFinite && line.wave.drift != 0:
            (motion.duration, motion.repeatCount, motion.beginTime, motion.isRemovedOnCompletion) = (1 / abs(cyclesPerSecond), .infinity, epoch, false)
            motion.preferredFrameRateRange = rate
            layer.add(motion, forKey: motion.keyPath)
        case (_, _): ()
        }
    }
}

private struct LineLayerView: NSViewRepresentable {
    final class Host: NSView {
        let line = RegionLineLayer()

        init() {
            super.init(frame: .zero)
            layer = line.layer
            wantsLayer = true
        }

        required init?(coder _: NSCoder) { nil }

        override func hitTest(_: NSPoint) -> NSView? { nil }
    }

    let drawing: RegionLineLayer.Drawing

    func makeNSView(context _: Context) -> Host { Host() }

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

    func body(content: Content) -> some View {
        content.overlay { isActive ? GeometryReader { proxy in lines(over: CGRect(origin: .zero, size: proxy.size)) }.allowsHitTesting(false).accessibilityHidden(true) : nil }
    }

    @ContentBuilder private func lines(over bounds: CGRect) -> some View {
        let activity = policy.budget.activity
        let held = policy.heldTime ?? (environment.accessibilityDimFlashingLights || environment.accessibilityReduceHighlightingEffects ? 0 : nil)
        let context = EffectContext(resolving: environment, authoredColors: styles.flatMap(\.colors), time: held ?? 0).with { context in context.headroom = policy.headroom }
        switch RegionLineLayer.Drawing(styles, in: bounds.size, along: outline, over: bounds, context: context, frameRate: held == nil ? frameRate : nil, activity: activity) {
        case let drawing?: LineLayerView(drawing: drawing)
        case nil:
            let transform = outline.layoutDirectionBehavior.transform(in: bounds, for: environment.layoutDirection)
            let path = outline.path(in: bounds).applying(transform)
            let cadence = Int(exactly: frameRate.upperBound.rounded(.down)).map { hz in RenderActivity.throttled(hz: hz) } ?? .active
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
    fileprivate var course: RegionStrand.Course? {
        let isWhole = part.y <= 0 || part.y >= 1
        let isEven = wave.bend == 0 && wave.turns.w == 0 && wave.turns.y >= 0 && abs(wave.turns.z) <= 8
        let isDrawn = isEven && tube == 0 && corner.x == 0 && width.x == width.y && across.z <= 0 && isWhole
        let brightens = wave.split == 0 && light.x == light.y && opacity.x <= opacity.y && (standing == 1 || color_count <= 1)
        return switch (isDrawn, wave.turns.x != 0, wave.turns.y != 0 || wave.period > 0, wave.turns.z != 0) {
        case (true, false, false, false) where standing == 0: .even
        case (true, true, false, false) where standing == 0: .turning
        case (true, false, false, true) where standing == 0: .sweeping
        case (true, false, true, false) where brightens: .running
        case (_, _, _, _): nil
        }
    }

    fileprivate func cycles(over region: CGRect, in size: CGSize) -> Int? {
        let beyond = max(size.width / max(region.width, 1), size.height / max(region.height, 1))
        let swept = Float(beyond) * (abs(wave.heading.x) + abs(wave.heading.y)) * abs(wave.turns.z) + 2 * abs(wave.drift)
        return course == .sweeping ? Int(exactly: swept.rounded(.up)) : 1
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
    public func overlay(_ styles: LayerStyle..., along outline: some InsettableShape, frameRate: ClosedRange<Float> = 30...60, isActive: Bool = true) -> some View {
        modifier(OutlinedLines(styles: styles, outline: outline, frameRate: frameRate, isActive: isActive))
    }
}
