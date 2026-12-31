internal import CasePaths
internal import CoreGraphics
internal import Interface

// --- [TYPES] ---------------------------------------------------------------------------

struct CanvasGrip: Equatable, Sendable {
    private let offset: CGSize

    init(of origin: CGPoint, at start: CGPoint, in viewport: CanvasViewport) {
        let anchor = origin.applying(viewport.worldToViewport)
        offset = CGSize(width: start.x - anchor.x, height: start.y - anchor.y)
    }

    func anchor(for pointer: CGPoint) -> CGPoint { CGPoint(x: pointer.x - offset.width, y: pointer.y - offset.height) }
}

@CasePathable @dynamicMemberLookup enum CanvasHold<Value> {
    case idle
    case holding(Value)
    case interrupted

    var cancelled: Self { updated { _ in nil } }

    func updated(_ change: (Value) -> Value?) -> Self { self.holding.map { change($0).map(Self.holding) ?? .interrupted } ?? self }

    func receiving(_ transition: Drag.Transition, start: (Drag.Sample) -> Value?, follow: (Value, Drag.Sample) -> Value?) -> (next: Self, landed: Value?) {
        switch (self, transition.phase, transition.sample) {
        case (.idle, .active, let sample?): (start(sample).map(Self.holding) ?? .interrupted, nil)
        case (.holding(let value), .active, let sample?): (follow(value, sample).map(Self.holding) ?? .interrupted, nil)
        case (.holding(let value), .ended, let sample?): (.idle, follow(value, sample))
        case (_, .active, _): (.interrupted, nil)
        case (_, .idle, _), (_, .pending, _), (_, .ended, _), (_, .cancelled, _): (.idle, nil)
        }
    }
}
