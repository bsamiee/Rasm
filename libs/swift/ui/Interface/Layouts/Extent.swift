public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public enum Extent: Hashable, Sendable {
    case points(CGFloat)
    case fraction(CGFloat)
    case content

    public func resolve(in limit: CGFloat, content: CGFloat? = nil) -> CGFloat? {
        let length: CGFloat? =
            switch self {
            case .points(let length): length
            case .fraction(let share): share <= 1 ? share * limit : nil
            case .content: content
            }
        return limit.positiveFinite.flatMap { limit in length?.positiveFinite.map { min($0, limit) } }
    }
}
