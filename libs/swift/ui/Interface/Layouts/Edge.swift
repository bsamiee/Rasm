public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct DirectionalShape: Shape {
    private var shape: AnyShape
    let layoutDirectionBehavior: LayoutDirectionBehavior

    init(_ shape: some Shape) { (self.shape, layoutDirectionBehavior) = (AnyShape(shape), shape.layoutDirectionBehavior) }

    var animatableData: AnyShape.AnimatableData {
        get { shape.animatableData }
        set { shape.animatableData = newValue }
    }

    func path(in rect: CGRect) -> Path { shape.path(in: rect) }

    func sizeThatFits(_ proposal: ProposedViewSize) -> CGSize { shape.sizeThatFits(proposal) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayoutDirectionBehavior {
    package nonisolated func transform(in bounds: CGRect, for direction: LayoutDirection) -> CGAffineTransform {
        self == .mirrors(in: direction) ? CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: bounds.minX + bounds.maxX, ty: 0) : .identity
    }
}

extension Axis {
    package var dimensions: (axes: Axis.Set, cross: Axis, margins: Edge.Set, start: Alignment, end: Alignment, startPoint: UnitPoint, endPoint: UnitPoint) {
        switch self {
        case .horizontal: (.horizontal, .vertical, .horizontal, .leading, .trailing, .leading, .trailing)
        case .vertical: (.vertical, .horizontal, .vertical, .top, .bottom, .top, .bottom)
        }
    }

    package func oriented<Value>(_ along: Value, _ across: Value) -> (Value, Value) { self == .horizontal ? (along, across) : (across, along) }
}

extension CGPoint { subscript(axis: Axis) -> CGFloat { axis.oriented(x, y).0 } }

extension View {
    func frame(along axis: Axis, minLength: CGFloat, maxLength: CGFloat, breadth: CGFloat) -> some View {
        let (minWidth, minHeight) = axis.oriented(minLength, breadth)
        let (maxWidth, maxHeight) = axis.oriented(maxLength, breadth)
        return frame(minWidth: minWidth, maxWidth: maxWidth, minHeight: minHeight, maxHeight: maxHeight)
    }
}

extension CGSize {
    subscript(axis: Axis) -> CGFloat { axis.oriented(width, height).0 }

    init(along axis: Axis, by length: CGFloat) {
        let (width, height) = axis.oriented(length, 0)
        self.init(width: width, height: height)
    }
}

extension Edge {
    public var isHorizontal: Bool { axis == .horizontal }

    var axis: Axis { direction.axis }

    func oriented<Value>(_ along: Value, _ across: Value) -> (Value, Value) { axis.oriented(along, across) }

    func outward(_ travel: CGVector) -> CGFloat { travel.dx * outwardNormal.dx + travel.dy * outwardNormal.dy }

    private var direction: (axis: Axis, opposite: Self, normal: CGVector) {
        switch self {
        case .top: (.vertical, .bottom, CGVector(dx: 0, dy: -1))
        case .leading: (.horizontal, .trailing, CGVector(dx: -1, dy: 0))
        case .bottom: (.vertical, .top, CGVector(dx: 0, dy: 1))
        case .trailing: (.horizontal, .leading, CGVector(dx: 1, dy: 0))
        }
    }

    public var opposite: Self { direction.opposite }
    public var outwardNormal: CGVector { direction.normal }

    public var unitPoint: UnitPoint { UnitPoint(x: (1 + outwardNormal.dx) / 2, y: (1 + outwardNormal.dy) / 2) }

    public func physical(in direction: LayoutDirection) -> Self { direction == .rightToLeft && isHorizontal ? opposite : self }
}
