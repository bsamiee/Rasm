public import CoreGraphics
internal import DequeModule
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowHistory: Hashable, Codable, Sendable {
    public let initialFrame: CGRect
    public let initialBounds: CGRect
    public let depth: Int
    public var appliedFrame: CGRect
    private var undoFrames: Deque<CGRect> = []
    private var redoFrames: Deque<CGRect> = []

    public var undoStack: [CGRect] { Array(undoFrames) }
    public var redoStack: [CGRect] { Array(redoFrames) }
    public var undoFrame: CGRect? { undoFrames.last }

    public init(from frame: CGRect, in bounds: CGRect, depth: Int = 128) { (initialFrame, initialBounds, self.depth, appliedFrame) = (frame, bounds, max(0, depth), frame) }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let depth = try fields.decode(Int.self, forKey: .depth)
        try DecodingError.require(depth >= 0, .dataCorruptedError(forKey: .depth, in: fields, debugDescription: "History depth cannot be negative"))
        try self.init(from: fields.decode(forKey: .initialFrame), in: fields.decode(forKey: .initialBounds), depth: depth)
        appliedFrame = try fields.decode(forKey: .appliedFrame)
        func stack(_ key: CodingKeys) throws(any Error) -> Deque<CGRect> {
            var frames = try fields.decode(Deque<CGRect>.self, forKey: key)
            frames.removeFirst(max(0, frames.count - depth))
            return frames
        }
        undoFrames = try stack(.undoFrames)
        redoFrames = try stack(.redoFrames)
    }

    public mutating func record(_ frame: CGRect, after previous: CGRect? = nil) {
        let departed = previous ?? appliedFrame
        appliedFrame = frame
        let records = frame != departed && depth > 0
        redoFrames = records ? [] : redoFrames
        undoFrames = records ? undoFrames.pushing(departed, depth: depth) : undoFrames
    }

    public mutating func undo() -> CGRect? { redoFrames.step(to: undoFrames.popLast(), current: &appliedFrame, depth: depth) }
    public mutating func redo() -> CGRect? { undoFrames.step(to: redoFrames.popLast(), current: &appliedFrame, depth: depth) }

    public func initialFrame(in bounds: CGRect) -> CGRect? { initialFrame.mapped(from: initialBounds, to: bounds) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Deque<CGRect> {
    fileprivate consuming func pushing(_ frame: CGRect, depth: Int) -> Self {
        removeFirst(Swift.max(0, count + 1 - depth))
        append(frame)
        return self
    }

    fileprivate mutating func step(to next: CGRect?, current: inout CGRect, depth: Int) -> CGRect? {
        next.map { frame in
            self = pushing(exchange(&current, with: frame), depth: depth)
            return frame
        }
    }
}
