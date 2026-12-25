public import CoreGraphics
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Edge {
    public var isHorizontal: Bool { self == .leading || self == .trailing }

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
