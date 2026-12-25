public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowHistory: Hashable, Codable, Sendable {
    public let initialFrame: CGRect
    public let initialBounds: CGRect
    public let depth: Int
    public var appliedFrame: CGRect
    public private(set) var undoStack: [CGRect] = []
    public private(set) var redoStack: [CGRect] = []

    public init(from frame: CGRect, in bounds: CGRect, depth: Int = 128) { (initialFrame, initialBounds, self.depth, appliedFrame) = (frame, bounds, max(0, depth), frame) }

    public mutating func record(_ frame: CGRect, after previous: CGRect? = nil) {
        switch previous ?? appliedFrame {
        case frame: ()
        case let departed: (undoStack, redoStack, appliedFrame) = ((undoStack + [departed]).suffix(depth), [], frame)
        }
    }

    public mutating func undo() -> CGRect? { step(from: \.undoStack, to: \.redoStack) }

    public mutating func redo() -> CGRect? { step(from: \.redoStack, to: \.undoStack) }

    public func initialFrame(in bounds: CGRect) -> CGRect? { initialBounds.isFiniteNonEmpty && bounds.isFiniteNonEmpty ? initialFrame.normalized(in: initialBounds).denormalized(in: bounds) : nil }

    private mutating func step(from source: WritableKeyPath<Self, [CGRect]>, to destination: WritableKeyPath<Self, [CGRect]>) -> CGRect? {
        self[keyPath: source].popLast().map { frame in
            self[keyPath: destination] = (self[keyPath: destination] + [exchange(&appliedFrame, with: frame)]).suffix(depth)
            return frame
        }
    }
}
