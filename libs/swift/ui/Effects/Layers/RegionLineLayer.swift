internal import Algorithms
internal import AppKit
internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
public import QuartzCore
internal import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class RegionLineLayer {
    public struct Drawing: Equatable, Sendable {
        public let size: CGSize
        fileprivate let region: CGRect
        fileprivate let paths: [Path]
        fileprivate let scale: CGFloat
        fileprivate let frameRate: ClosedRange<Float>?
        fileprivate let strands: [RegionStrand]

        public init?(
            _ styles: [LayerStyle], in size: CGSize, around region: CGRect, context: EffectContext, frameRate: ClosedRange<Float>? = nil, outline: (CGFloat) -> Path
        ) {
            let lowered = styles.lowered(in: context.with { still in still.time = 0 }, lean: 0)
            let strands = zip(styles, lowered.styles).compactMap { style, row in RegionStrand(style, row, of: lowered) }
            switch strands.count {
            case styles.count:
                (self.size, self.region, scale, self.frameRate, self.strands) = (size, region, 1 / context.pixelLength, frameRate, strands)
                paths = strands.map { strand in outline(strand.middle) }
            default: return nil
            }
        }
    }

    private static let epoch = CACurrentMediaTime()

    public let layer = CALayer()
    private var shown: Drawing?

    public init() { layer.isGeometryFlipped = true }

    public func show(_ drawing: Drawing?) {
        switch drawing == shown {
        case true: ()
        case false:
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let epoch = layer.convertTime(Self.epoch, from: nil)
            layer.sublayers = drawing.map { drawing in zip(drawing.strands, drawing.paths).map { strand, path in strand.layer(along: path, of: drawing, since: epoch) } }
            CATransaction.commit()
            shown = drawing
        }
    }
}

private struct RegionStrand: Equatable, Sendable {
    enum Course: Sendable {
        case even
        case turning
        case sweeping
        case running
    }

    private static let steps = 64
    private static let bands = 32

    let line: effect_layer_line
    let cyclesPerSecond: Double
    private let course: Course
    private let ink: [SIMD4<Float>]
    private let gamut: Gamut

    init?(_ style: LayerStyle, _ row: effect_layer_style, of lowered: LoweredStyles) {
        let isPlain = row.side == effect_layer_style_side_over && row.offset == .zero && row.spread == 0 && style.curve.isEmpty && style.mode == .blending_mode_code_normal
        switch (style.line, lowered.lines.dropFirst(max(Int(row.line) - 1, 0)).first) {
        case (let stated?, let line?) where isPlain:
            switch line.course {
            case let course?:
                let colors = lowered.colors[Int(line.first_color)..<Int(line.first_color + line.color_count)]
                (self.line, cyclesPerSecond, self.course) = (line, stated.cyclesPerSecond, course)
                (ink, gamut) = colors.isEmpty ? ([row.color], .sRGB) : (Array(colors), .displayP3)
            case nil: return nil
            }
        case (_, _): return nil
        }
    }

    static func == (left: Self, right: Self) -> Bool { left.line == right.line && left.cyclesPerSecond == right.cyclesPerSecond && left.ink == right.ink }

    var middle: CGFloat { CGFloat(line.place + line.side * line.width.y / 2) }

    private var way: Float { cyclesPerSecond < 0 ? -line.wave.drift : line.wave.drift }

    private var start: Float { line.wave.drift * line.phase - line.wave.offset }

    private var shed: CGFloat { line.glow.z > 0 ? CGFloat(line.glow.x * line.glow.y * line.width.y) : 0 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

    internal var stretches: [(start: Double, length: Double, opacity: Double)] {
                let pulse = wave.pulse
        let bands = pulse.rise + pulse.fall > 0 ? 32 : 1
        let shown = { (share: Double) in
            let level = Double(wave.trough) + (1 - Double(wave.trough)) * share
            return Double(opacity.x) + Double(opacity.y - opacity.x) * level
        }
        let rest = shown(0) > 0 ? [(start: 0.0, length: 1.0, opacity: shown(0))] : []
        let raised = (1...bands).map { band in
            let slope = 0.5 - sin(asin(1 - (2 * Double(band) - 1) / Double(bands)) / 3)
            let (below, held) = (shown(Double(band - 1) / Double(bands)), shown(Double(band) / Double(bands)))
            let length = Double(pulse.hold) + Double(pulse.rise + pulse.fall) * (1 - slope)
            return (start: -Double(pulse.hold) / 2 - Double(pulse.rise) * (1 - slope), length: length, opacity: below < 1 ? (held - below) / (1 - below) : 0)
        }
        return rest + raised.filter { stretch in stretch.length > 0 && stretch.opacity > 0 }
    }
}

// --- [WAVES]

extension RegionStrand {
    private func level(at turn: Float) -> Float { line.wave.trough + (1 - line.wave.trough) * pulse_level(line.wave.pulse, turn) }

    private func tone(at level: Float) -> SIMD4<Float> {
        let place = min(max(level, 0), 1) * Float(ink.count - 1)
        let (first, second, share) = (ink[Int(place)], ink[min(Int(place) + 1, ink.count - 1)], place - place.rounded(.down))
        let alpha = first.w + (second.w - first.w) * share
        let light = first * first.w + (second * second.w - first * first.w) * share
        return alpha > 0 ? SIMD4(lowHalf: light.lowHalf / alpha, highHalf: SIMD2(light.z / alpha, alpha)) : .zero
    }

    private func color(at turn: Float) -> CGColor {
        let levels = SIMD3(level(at: turn - line.wave.split), level(at: turn), level(at: turn + line.wave.split))
        let (red, green, blue) = (tone(at: levels.x), tone(at: levels.y), tone(at: levels.z))
        let light = Double(line.light.x + (line.light.y - line.light.x) * levels.y)
        let opacity = green.w * (line.opacity.x + (line.opacity.y - line.opacity.x) * levels.y)
        return PerceptualColor(gamut: gamut, linear: SIMD3(Double(red.x), Double(green.y), Double(blue.z)) * light, alpha: Double(opacity)).cgColor
    }

    private var standing: [CGColor] {
        let steps = ink.count > 1 ? Self.steps : 0
        return (0...steps).map { step in
            let tone = tone(at: Float(step) / Float(max(steps, 1)))
            return PerceptualColor(gamut: gamut, linear: SIMD3(Double(tone.x), Double(tone.y), Double(tone.z)) * Double(line.light.y), alpha: Double(tone.w)).cgColor
        }
    }
}

// --- [LAYERS]

extension RegionStrand {
    @MainActor fileprivate func layer(along path: Path, of drawing: RegionLineLayer.Drawing, since epoch: CFTimeInterval) -> CALayer {
        let bounds = CGRect(origin: .zero, size: drawing.size)
        let holder = CALayer(framed: bounds, scale: drawing.scale)
        holder.mask = coverage(along: path.cgPath, in: bounds, scale: drawing.scale)
        holder.sublayers = [painted(along: path, of: drawing, in: bounds, since: epoch)]
        return holder
    }

    @MainActor private func coverage(along path: CGPath, in bounds: CGRect, scale: CGFloat) -> CALayer {
        let reach = SIMD2(line.glow.x * line.width.y, line.glow.y)
        let falling = (0...Self.steps).map { step in effect_layer_tube_glow(Float(shed) * Float(step) / Float(Self.steps), reach) }
        let glow = (shed > 0 ? Array(1...Self.bands) : []).map { band in
            let (below, held) = (Double(band - 1) / Double(Self.bands), Double(band) / Double(Self.bands))
            let away = shed * CGFloat(falling.partitioningIndex { light in Double(light) < (below + held) / 2 }) / CGFloat(Self.steps)
            let share = Double(min(line.glow.z, 1))
            return CAShapeLayer(stroking: path, width: CGFloat(line.width.y) + 2 * away, opacity: share * (held - below) / (1 - share * below), in: bounds, scale: scale)
        }
        let mask = CALayer(framed: bounds, scale: scale)
        mask.sublayers = glow + [CAShapeLayer(stroking: path, width: CGFloat(line.width.y), opacity: 1, in: bounds, scale: scale)]
        (mask.shouldRasterize, mask.rasterizationScale) = (true, scale)
        return mask
    }

    @MainActor private func painted(along path: Path, of drawing: RegionLineLayer.Drawing, in bounds: CGRect, since epoch: CFTimeInterval) -> CALayer {
        let (region, rate) = (drawing.region, drawing.frameRate)
        let middle = CGPoint(x: region.midX, y: region.midY)
        switch course {
        case .even:
            let paint = CALayer(framed: bounds, scale: drawing.scale)
            paint.backgroundColor = color(at: start)
            let motion = CAKeyframeAnimation(keyPath: #keyPath(CALayer.backgroundColor))
            motion.values = (0...Self.steps).map { step in color(at: start + way * Float(step) / Float(Self.steps)) }
            play(motion, on: paint, at: rate, since: epoch)
            return paint
        case .turning:
            let colors = (0...Self.steps).map { step in color(at: line.wave.turns.x * Float(step) / Float(Self.steps) + start) }
            let cone = CAGradientLayer(around: middle, side: 2 * hypot(bounds.width, bounds.height), colors: colors)
            let motion = CABasicAnimation(keyPath: "transform.rotation.z")
            motion.byValue = -2 * Double.pi * Double(way / line.wave.turns.x)
            play(motion, on: cone, at: rate, since: epoch)
            return cone
        case .sweeping:
            let (waves, heading) = (abs(line.wave.turns.z), CGVector(dx: CGFloat(line.wave.heading.x), dy: CGFloat(line.wave.heading.y)))
            let side = max(region.width, region.height, 1)
            let beyond = max(bounds.width / max(region.width, 1), bounds.height / max(region.height, 1))
            let count = (Float(beyond * (abs(heading.dx) + abs(heading.dy))) * waves + 2 * abs(line.wave.drift)).rounded(.up)
            let (length, steps) = (side * CGFloat(count / waves), Int(count) * Self.steps)
            let sheet = CAGradientLayer()
            sheet.colors = (0...steps).map { step in color(at: (line.wave.turns.z < 0 ? -count : count) * (Float(step) / Float(steps) - 0.5) + start) }
            (sheet.startPoint, sheet.endPoint) = (CGPoint(x: 0.5 - heading.dx / 2, y: 0.5 - heading.dy / 2), CGPoint(x: 0.5 + heading.dx / 2, y: 0.5 + heading.dy / 2))
            (sheet.bounds, sheet.position) = (CGRect(x: 0, y: 0, width: length, height: length), CGPoint(x: side / 2, y: side / 2))
            let motion = CABasicAnimation(keyPath: #keyPath(CALayer.position))
            let shift = -side * CGFloat(way / line.wave.turns.z)
            motion.byValue = NSValue(point: CGPoint(x: heading.dx * shift, y: heading.dy * shift))
            play(motion, on: sheet, at: rate, since: epoch)
            let stretched = CALayer()
            (stretched.bounds, stretched.position) = (CGRect(x: 0, y: 0, width: side, height: side), middle)
            stretched.transform = CATransform3DMakeScale(region.width / side, region.height / side, 1)
            stretched.sublayers = [sheet]
            return stretched
        case .running:
            let length = path.length
            let count = line.wave.period > 0 ? max(1, (length / Double(line.wave.period * line.width.y)).rounded()) : max(abs(Double(line.wave.turns.y)), 1)
            let (wave, laps) = (length / count, line.wave.period > 0 ? Double(way) : Double(way) / count)
            let paint = CAGradientLayer(around: middle, side: 2 * hypot(bounds.width, bounds.height), colors: standing.count > 1 ? standing : standing + standing)
            let lit = CALayer(framed: bounds.offsetBy(dx: paint.bounds.midX - middle.x, dy: paint.bounds.midY - middle.y), scale: drawing.scale)
            let from = Double(line.wave.drift * line.phase) * (line.wave.period > 0 ? count : 1) - Double(line.wave.offset)
            lit.sublayers = (length > 0 ? line.stretches : []).map { stretch in
                let band = CAShapeLayer(stroking: path.cgPath, width: CGFloat(line.width.y) + 2 * shed, opacity: stretch.opacity, in: bounds, scale: drawing.scale)
                band.lineDashPattern = stretch.length < 1 ? [NSNumber(value: stretch.length * wave), NSNumber(value: (1 - stretch.length) * wave)] : nil
                band.lineDashPhase = CGFloat((from - stretch.start) * wave)
                let motion = CABasicAnimation(keyPath: #keyPath(CAShapeLayer.lineDashPhase))
                motion.byValue = laps * length
                play(stretch.length < 1 ? motion : nil, on: band, at: rate, since: epoch)
                return band
            }
            paint.mask = lit
            return paint
        }
    }

    @MainActor private func play(_ motion: CAPropertyAnimation?, on layer: CALayer, at rate: ClosedRange<Float>?, since epoch: CFTimeInterval) {
        switch (motion, rate) {
        case (let motion?, let rate?) where cyclesPerSecond != 0 && cyclesPerSecond.isFinite && line.wave.drift != 0:
            (motion.duration, motion.repeatCount, motion.beginTime, motion.isRemovedOnCompletion) = (1 / abs(cyclesPerSecond), .infinity, epoch, false)
            motion.preferredFrameRateRange = CAFrameRateRange(minimum: rate.lowerBound, maximum: rate.upperBound, preferred: rate.upperBound)
            layer.add(motion, forKey: motion.keyPath)
        case (_, _): ()
        }
    }
}

extension CALayer {
    fileprivate convenience init(framed frame: CGRect, scale: CGFloat) {
        self.init()
        (self.frame, contentsScale) = (frame, scale)
    }
}

extension CAShapeLayer {
    fileprivate convenience init(stroking path: CGPath, width: CGFloat, opacity: Double, in bounds: CGRect, scale: CGFloat) {
        self.init(framed: bounds, scale: scale)
        (self.path, fillColor, strokeColor, lineWidth, self.opacity) = (path, nil, CGColor(gray: 1, alpha: 1), width, Float(opacity))
    }
}

extension CAGradientLayer {
    fileprivate convenience init(around middle: CGPoint, side: CGFloat, colors: [CGColor]) {
        self.init()
        (type, startPoint, endPoint) = (.conic, CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 0.5))
        (bounds, position, self.colors) = (CGRect(x: 0, y: 0, width: side, height: side), middle, colors)
    }
}

extension Path {
    fileprivate var length: Double {
        var (total, start, last) = (0.0, CGPoint.zero, CGPoint.zero)
        func advance(to point: CGPoint) {
            total += hypot(point.x - last.x, point.y - last.y)
            last = point
        }
        Path(cgPath.flattened(threshold: 0.25)).forEach { element in
            switch element {
            case .move(let point): (start, last) = (point, point)
            case .line(let point), .quadCurve(let point, _), .curve(let point, _, _): advance(to: point)
            case .closeSubpath: advance(to: start)
            }
        }
        return total
    }
}

// --- [VIEWS]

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
}

private struct OutlinedLines<Outline: InsettableShape>: ViewModifier {
    @Environment(\.surfaceEffectContext) private var context
    var policy = EffectPolicy()
    let styles: [LayerStyle]
    let outline: Outline
    let frameRate: ClosedRange<Float>
    let isActive: Bool

    func body(content: Content) -> some View {
        content.overlay { isActive ? GeometryReader { proxy in lines(over: CGRect(origin: .zero, size: proxy.size)) }.allowsHitTesting(false).accessibilityHidden(true) : nil }
    }

    @ContentBuilder private func lines(over bounds: CGRect) -> some View {
        let activity = policy.budget().activity
        let ceiling = min(frameRate.upperBound, activity.effectiveHz.map { hz in Float(hz) } ?? .infinity)
        let rate = activity.isPaused ? nil : min(frameRate.lowerBound, ceiling)...ceiling
        switch RegionLineLayer.Drawing(styles, in: bounds.size, around: bounds, context: context, frameRate: rate, outline: { away in outline.inset(by: -away).path(in: bounds) }) {
        case let drawing?: LineLayerView(drawing: drawing)
        case nil: Color.clear.surfaceEffect(LayerBody(outline: .path(outline.path(in: bounds)), surface: nil, styles: styles))
        }
    }
}

extension View {
    public func overlay(_ styles: LayerStyle..., along outline: some InsettableShape, frameRate: ClosedRange<Float> = 30...60, isActive: Bool = true) -> some View {
        modifier(OutlinedLines(styles: styles, outline: outline, frameRate: frameRate, isActive: isActive))
    }
}
