// --- [TYPES] ---------------------------------------------------------------------------

public protocol Ranged<Frame> {
    associatedtype Frame = Void

    func refusals(in frame: Frame) -> [RenderingError.Refusal]
}

extension Ranged where Frame == Void { public var refusals: [RenderingError.Refusal] { refusals(in: ()) } }

public protocol RecordGroup { mutating func hold(in holder: inout RecordHolder) }

extension RecordGroup {
    public var held: Self { answered.held }

    private var answered: (held: Self, refusals: [RenderingError.Refusal]) {
        var (group, holder) = (self, RecordHolder())
        group.hold(in: &holder)
        return (group, holder.refusals)
    }

    public func refusals(in _: Void) -> [RenderingError.Refusal] { answered.refusals }
}

public struct RecordHolder: Sendable {
    fileprivate var refusals: [RenderingError.Refusal] = []

    @_disfavoredOverload public mutating func hold<Record: BitwiseCopyable>(_ record: inout Record, storage: RecordStorage<Record>? = nil) {
        refusals += (storage?.layout ?? RecordLayout(of: Record.self)).hold(&record)
    }

    public mutating func hold<Record: BitwiseCopyable>(_ record: inout Record?, storage: RecordStorage<Record>? = nil) {
        record = record.map { stated in
            var held = stated
            hold(&held, storage: storage)
            return held
        }
    }

    public mutating func hold<Record: BitwiseCopyable>(_ rows: inout [Record], storage: RecordStorage<Record>? = nil) { refusals += (storage?.layout ?? RecordLayout(of: Record.self)).hold(&rows) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array: Ranged where Element: Ranged { public func refusals(in frame: Element.Frame) -> [RenderingError.Refusal] { flatMap { element in element.refusals(in: frame) } } }
extension Optional: Ranged where Wrapped: Ranged { public func refusals(in frame: Wrapped.Frame) -> [RenderingError.Refusal] { map { wrapped in wrapped.refusals(in: frame) } ?? [] } }
