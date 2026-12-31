public import CoreGraphics
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowHistory: Hashable, Codable, Sendable {
    public let initialFrame: CGRect
    public let initialBounds: CGRect
    public let depth: Int
    public var appliedFrame: CGRect
    public private(set) var undoStack: [CGRect] = []
    public private(set) var redoStack: [CGRect] = []

    public init(from frame: CGRect, in bounds: CGRect, depth: Int = 128) { (initialFrame, initialBounds, self.depth, appliedFrame) = (frame, bounds, max(0, depth), frame) }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let depth = try fields.decode(Int.self, forKey: .depth)
        try DecodingError.require(depth >= 0, .dataCorruptedError(forKey: .depth, in: fields, debugDescription: "History depth cannot be negative"))
        try self.init(from: fields.decode(forKey: .initialFrame), in: fields.decode(forKey: .initialBounds), depth: depth)
        appliedFrame = try fields.decode(forKey: .appliedFrame)
        (undoStack, redoStack) = try (fields.decode([CGRect].self, forKey: .undoStack).suffix(depth), fields.decode([CGRect].self, forKey: .redoStack).suffix(depth))
    }

    public mutating func record(_ frame: CGRect, after previous: CGRect? = nil) {
        let departed = previous ?? appliedFrame
        appliedFrame = frame
        switch frame {
        case departed: return
        case _ where depth == 0: return
        default:
            redoStack.removeAll()
            push(departed, onto: \.undoStack)
        }
    }

    public mutating func undo() -> CGRect? { step(from: \.undoStack, to: \.redoStack) }
    public mutating func redo() -> CGRect? { step(from: \.redoStack, to: \.undoStack) }

    public func initialFrame(in bounds: CGRect) -> CGRect? { initialBounds.isFiniteNonEmpty && bounds.isFiniteNonEmpty ? initialFrame.normalized(in: initialBounds).denormalized(in: bounds) : nil }

    private mutating func step(from source: WritableKeyPath<Self, [CGRect]>, to destination: WritableKeyPath<Self, [CGRect]>) -> CGRect? {
        self[keyPath: source].popLast().map { frame in
            push(appliedFrame, onto: destination)
            appliedFrame = frame
            return frame
        }
    }

    private mutating func push(_ frame: CGRect, onto stack: WritableKeyPath<Self, [CGRect]>) {
        self[keyPath: stack].append(frame)
        self[keyPath: stack].removeFirst(max(0, self[keyPath: stack].count - depth))
    }
}
