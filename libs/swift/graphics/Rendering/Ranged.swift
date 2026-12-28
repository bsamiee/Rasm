// --- [TYPES] ---------------------------------------------------------------------------

public protocol Ranged<Frame> {
    associatedtype Frame = Void

    func refusals(in frame: Frame) -> [RenderingError.Refusal]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Ranged where Frame == Void { public var refusals: [RenderingError.Refusal] { refusals(in: ()) } }

extension Array: Ranged where Element: Ranged { public func refusals(in frame: Element.Frame) -> [RenderingError.Refusal] { flatMap { element in element.refusals(in: frame) } } }

extension Optional: Ranged where Wrapped: Ranged { public func refusals(in frame: Wrapped.Frame) -> [RenderingError.Refusal] { map { wrapped in wrapped.refusals(in: frame) } ?? [] } }
