// --- [OPERATIONS] ------------------------------------------------------------------------

enum SelectionNavigation {
    enum Boundary {
        case clamp
        case wrap
    }

    static func step<ID: Equatable>(
        in eligible: [ID],
        current: ID?,
        offset: Int,
        boundary: Boundary,
    ) -> ID? {
        guard !eligible.isEmpty else { return nil }
        guard let current, let index = eligible.firstIndex(of: current) else {
            return offset < 0 ? eligible.last : eligible.first
        }
        let lower = -index
        let upper = eligible.count - index - 1
        let displacement =
            switch boundary {
                case .clamp:
                    min(max(offset, lower), upper)
                case .wrap:
                    switch offset % eligible.count {
                        case let remainder where remainder < lower: remainder + eligible.count
                        case let remainder where remainder > upper: remainder - eligible.count
                        case let remainder: remainder
                    }
            }
        return eligible[index + displacement]
    }
}
