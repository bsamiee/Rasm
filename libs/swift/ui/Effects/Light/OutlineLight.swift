internal import AppKit
internal import Interface
internal import MemberwiseInit
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct OutlineLight: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Stop: Equatable, Sendable {
        public var location: Double
        public var strength: Double
    }

    public var colors: [Color] = [.accentColor, .white, .accentColor]
    public var beam: [Stop] = [Stop(location: 0, strength: 0), Stop(location: 0.3, strength: 1), Stop(location: 0.4, strength: 0)]
    public var width: CGFloat = 1.5
    public var glow: CGFloat = 6
    public var lap: Duration = .seconds(3.2)
    public var frameRate: ClosedRange<Float> = 30...60
    public var bands: Int = 32

    internal var dashes: [(start: Double, length: Double, opacity: Double)] {
        let stops = beam.map { stop in Stop(location: min(max(0, stop.location), 1), strength: min(max(0, stop.strength), 1)) }.sorted { left, right in left.location < right.location }
        let peak = stops.indices.max { left, right in stops[left].strength < stops[right].strength }
        let count = min(max(bands, 1), 64)
        let crest: Double = peak.map { index in stops[index].strength } ?? 0
        let levels: [Double] = (0...count).map { (step: Int) -> Double in crest * Double(step) / Double(count) }
        func crossing(_ level: Double, from peak: Int, through path: some Sequence<Int>) -> Double {
            let slopes = zip([peak] + path, path)
            let edge = slopes.first { _, outer in stops[outer].strength < level }
            return edge.map { inner, outer in
                let (near, far) = (stops[inner], stops[outer])
                return far.location + (near.location - far.location) * (level - far.strength) / (near.strength - far.strength)
            } ?? Array(path).last.map { stops[$0].location } ?? stops[peak].location
        }
        return peak.map { peak in
            zip(levels, levels.dropFirst()).compactMap { below, level -> (start: Double, length: Double, opacity: Double)? in
                let start = crossing(level, from: peak, through: stops.indices[..<peak].reversed())
                let end = crossing(level, from: peak, through: stops.indices[(peak + 1)...])
                return level > below ? (start: start, length: end - start, opacity: 1 - (1 - level) / (1 - below)) : nil
            }
        } ?? []
    }
}

private struct OutlineLightLayer<Outline: InsettableShape>: NSViewRepresentable {
    let light: OutlineLight
    let outline: Outline
    let size: CGSize
    let activity: RenderActivity

    func makeNSView(context _: Context) -> OutlineLightView { OutlineLightView() }

    func updateNSView(_ view: OutlineLightView, context: Context) {
        let ceiling = min(light.frameRate.upperBound, activity.effectiveHz.map { hz in Float(hz) } ?? .infinity)
        view.show(
            OutlineLightView.Drawing(
                light: light, path: outline.inset(by: light.width / 2).path(in: CGRect(origin: .zero, size: size)), size: size, colors: light.colors.map { $0.resolve(in: context.environment) },
                scale: context.environment.displayScale, frameRate: activity.isPaused || light.lap <= .zero ? nil : min(light.frameRate.lowerBound, ceiling)...ceiling))
    }
}

private final class OutlineLightView: NSView {
    struct Drawing: Equatable {
        let light: OutlineLight
        let path: Path
        let size: CGSize
        let colors: [Color.Resolved]
        let scale: CGFloat
        let frameRate: ClosedRange<Float>?
    }

    private static let epoch = CACurrentMediaTime()

    private var shown: Drawing?

    init() {
        super.init(frame: .zero)
        layer = CALayer()
        layer?.isGeometryFlipped = true
        wantsLayer = true
    }

    required init?(coder _: NSCoder) { nil }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    func show(_ drawing: Drawing) {
        switch drawing == shown {
        case true: ()
        case false:
            shown = drawing
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.sublayers = drawing.size.width > 0 && drawing.size.height > 0 ? [glow(of: drawing), line(of: drawing)].compactMap(\.self) : []
            CATransaction.commit()
        }
    }

    private func line(of drawing: Drawing) -> CALayer? { lit(drawing, stroke: drawing.light.width, blur: 0) }

    private func glow(of drawing: Drawing) -> CALayer? { drawing.light.glow > 0 ? lit(drawing, stroke: drawing.light.width + 6 * drawing.light.glow, blur: drawing.light.glow) : nil }

    private func lit(_ drawing: Drawing, stroke: CGFloat, blur: CGFloat) -> CALayer? {
        let margin = stroke / 2
        let colors = drawing.colors.map { resolved in Color(resolved) }
        let ring = drawing.path.stroke(AngularGradient(colors: colors + colors.prefix(1), center: .center), lineWidth: drawing.light.width)
        let renderer = ImageRenderer(content: ring.frame(width: drawing.size.width, height: drawing.size.height).padding(margin).blur(radius: blur))
        renderer.scale = drawing.scale
        return renderer.cgImage.map { picture in
            let lit = CALayer()
            lit.frame = CGRect(origin: .zero, size: drawing.size).insetBy(dx: -margin, dy: -margin)
            lit.contents = picture
            lit.contentsScale = drawing.scale
            lit.mask = drawing.frameRate.map { rate in beam(of: drawing, stroke: stroke, margin: margin, at: rate) }
            return lit
        }
    }

    private func beam(of drawing: Drawing, stroke: CGFloat, margin: CGFloat, at rate: ClosedRange<Float>) -> CALayer {
        let path = drawing.path.offsetBy(dx: margin, dy: margin)
        let length = path.length
        let mask = CALayer()
        mask.frame = CGRect(x: 0, y: 0, width: drawing.size.width + 2 * margin, height: drawing.size.height + 2 * margin)
        mask.sublayers = (length > 0 ? drawing.light.dashes : []).map { dash in
            let band = CAShapeLayer()
            band.path = path.cgPath
            band.fillColor = nil
            band.strokeColor = CGColor(gray: 1, alpha: 1)
            band.lineWidth = stroke
            band.opacity = Float(dash.opacity)
            band.lineDashPattern = [dash.length * length, (1 - dash.length) * length].map { NSNumber(value: $0) }
            band.lineDashPhase = -dash.start * length
            let lap = CABasicAnimation(keyPath: #keyPath(CAShapeLayer.lineDashPhase))
            lap.byValue = -length
            lap.duration = drawing.light.lap / .seconds(1)
            lap.repeatCount = .infinity
            lap.beginTime = band.convertTime(Self.epoch, from: nil)
            lap.preferredFrameRateRange = CAFrameRateRange(minimum: rate.lowerBound, maximum: rate.upperBound, preferred: rate.upperBound)
            band.add(lap, forKey: #keyPath(CAShapeLayer.lineDashPhase))
            return band
        }
        return mask
    }
}

private struct OutlineLightModifier<Outline: InsettableShape>: ViewModifier {
    let light: OutlineLight
    let outline: Outline
    let isActive: Bool
    var policy = EffectPolicy()

    func body(content: Content) -> some View {
        content.overlay {
            isActive
                ? GeometryReader { proxy in OutlineLightLayer(light: light, outline: outline, size: proxy.size, activity: policy.budget().activity) }.allowsHitTesting(false).accessibilityHidden(true)
                : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

extension View {
    public func outlineLight(_ light: OutlineLight = OutlineLight(), in outline: some InsettableShape, isActive: Bool = true) -> some View {
        modifier(OutlineLightModifier(light: light, outline: outline, isActive: isActive))
    }
}
