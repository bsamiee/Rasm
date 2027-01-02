internal import Color
public import CoreGraphics
internal import Desktop
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct StrokePad<Placeholder: View>: View {
    @Binding private var points: [SIMD2<Double>]
    private let aspectRatio: CGFloat?
    private let fit: CanvasFit?
    private let stroke: StrokeStyle?
    private let marker: CGFloat?
    private let placeholder: Placeholder

    @GestureState private var drawing: [CGPoint] = []
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    public init(
        points: Binding<[SIMD2<Double>]>, aspectRatio: CGFloat? = 2, fit: CanvasFit? = nil, stroke: StrokeStyle? = nil, markerDiameter: CGFloat? = nil,
        @ContentBuilder placeholder: () -> Placeholder = { EmptyView() }
    ) {
        self.aspectRatio = aspectRatio
        (_points, self.fit, self.stroke, marker, self.placeholder) = (points, fit, stroke, markerDiameter, placeholder())
    }

    public var body: some View {
        let samples = drawing.isEmpty ? points.map { CGPoint(x: $0.x, y: $0.y) }.filter(\.isFinite) : drawing
        let shape = theme.surfaceShape(.control)
        let diameter = marker ?? theme.spacing.md
        let style = stroke ?? StrokeStyle(lineWidth: theme.spacing.xxs, lineCap: .round, lineJoin: .round)
        shape.fill(.theme(.hover)).overlay {
            if let first = samples.first {
                let path = Path { $0.addLines(samples) }
                GeometryReader { geometry in
                    let bounds = path.boundingRect.union(CGRect(origin: first, size: .zero)).insetBy(dx: -style.lineWidth / 2, dy: -style.lineWidth / 2)
                    let viewport = CanvasViewport().fitted(to: bounds, in: CGRect(origin: .zero, size: geometry.size), policy: fit ?? CanvasFit(margin: diameter))
                    let transform = drawing.isEmpty ? viewport?.worldToViewport ?? .identity : .identity
                    path.applying(transform).stroke(.tint, style: style)
                    Circle().fill(.tint).frame(width: diameter, height: diameter).position(first.applying(transform))
                }
            } else {
                placeholder.foregroundStyle(.secondary)
            }
        }.clipShape(shape).contentShape(shape).gesture(
            DragGesture().updating($drawing) { value, draft, _ in draft.append(contentsOf: draft.isEmpty ? [value.startLocation, value.location] : [value.location]) }.onEnded { value in
                let samples = drawing.isEmpty ? [value.startLocation] : drawing
                let tail = samples.last == value.location ? [] : [value.location]
                points = (samples + tail).map { SIMD2(Double($0.x), Double($0.y)) }
            }, isEnabled: isEnabled
        ).aspectRatio(aspectRatio, contentMode: .fit)
    }
}
