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

extension Axis { func oriented<Value>(_ along: Value, _ across: Value) -> (Value, Value) { self == .horizontal ? (along, across) : (across, along) } }

extension CGSize {
    init(along axis: Axis, by length: CGFloat) {
        let (width, height) = axis.oriented(length, 0)
        self.init(width: width, height: height)
    }
}

extension Edge {
    public var isHorizontal: Bool { self == .leading || self == .trailing }

    var axis: Axis { isHorizontal ? .horizontal : .vertical }

    func oriented<Value>(_ along: Value, _ across: Value) -> (Value, Value) { axis.oriented(along, across) }

    func outward(_ travel: CGVector) -> CGFloat { travel.dx * outwardNormal.dx + travel.dy * outwardNormal.dy }

    public var opposite: Self {
        switch self {
        case .top: .bottom
        case .leading: .trailing
        case .bottom: .top
        case .trailing: .leading
        }
    }

    public var outwardNormal: CGVector {
        switch self {
        case .top: CGVector(dx: 0, dy: -1)
        case .leading: CGVector(dx: -1, dy: 0)
        case .bottom: CGVector(dx: 0, dy: 1)
        case .trailing: CGVector(dx: 1, dy: 0)
        }
    }

    public var unitPoint: UnitPoint { UnitPoint(x: (1 + outwardNormal.dx) / 2, y: (1 + outwardNormal.dy) / 2) }

    public func physical(in direction: LayoutDirection) -> Self { direction == .rightToLeft && isHorizontal ? opposite : self }
}
