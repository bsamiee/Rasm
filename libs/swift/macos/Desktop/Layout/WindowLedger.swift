internal import Algorithms
public import CoreGraphics

// --- [MODELS] --------------------------------------------------------------------------

public struct LedgerEntry: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public fileprivate(set) var initialFrame: CGRect
    public fileprivate(set) var initialDisplayBounds: CGRect
    public fileprivate(set) var lastAppliedFrame: CGRect
    public fileprivate(set) var undoStack: [CGRect] = []
    public fileprivate(set) var redoStack: [CGRect] = []

    // --- [HISTORY]

    fileprivate consuming func keeping(_ depth: Int) -> Self {
        undoStack.push([], keeping: depth)
        redoStack.push([], keeping: depth)
        return self
    }

    fileprivate mutating func record(_ frame: CGRect, after previous: CGRect?, keeping depth: Int) {
        undoStack.push([previous].compacted(), keeping: depth)
        (redoStack, lastAppliedFrame) = ([], frame)
    }

    fileprivate mutating func step(from source: WritableKeyPath<Self, [CGRect]>, to destination: WritableKeyPath<Self, [CGRect]>, keeping depth: Int) -> CGRect? {
        self[keyPath: source].popLast().map { frame in
            let departed = exchange(&lastAppliedFrame, with: frame)
            self[keyPath: destination].push([departed], keeping: depth)
            return frame
        }
    }
}

public struct WindowLedger<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public private(set) var entries: [WindowID: LedgerEntry]
    public let undoDepth: Int

    public init(entries: [WindowID: LedgerEntry] = [:], undoDepth: Int? = nil) {
        let depth = max(0, undoDepth ?? 128)
        (self.entries, self.undoDepth) = (entries.mapValues { entry in entry.keeping(depth) }, depth)
    }

    // --- [HISTORY]

    public consuming func recording(_ frame: CGRect, previousFrame: CGRect?, for windowID: WindowID, in display: DisplayFrame) -> Self {
        entries[windowID, default: LedgerEntry(initialFrame: previousFrame ?? frame, initialDisplayBounds: display.usableBounds, lastAppliedFrame: frame)].record(
            frame, after: previousFrame, keeping: undoDepth)
        return self
    }

    public consuming func undo(for windowID: WindowID) -> (ledger: Self, frame: CGRect?) {
        let depth = undoDepth
        let frame = entries[windowID]?.step(from: \.undoStack, to: \.redoStack, keeping: depth)
        return (self, frame)
    }

    public consuming func redo(for windowID: WindowID) -> (ledger: Self, frame: CGRect?) {
        let depth = undoDepth
        let frame = entries[windowID]?.step(from: \.redoStack, to: \.undoStack, keeping: depth)
        return (self, frame)
    }

    package mutating func settle(_ requested: CGRect, for windowID: WindowID, applied: CGRect?, restoring previous: LedgerEntry?) {
        switch applied {
        case nil: entries[windowID] = previous
        case let actual? where entries[windowID]?.lastAppliedFrame == requested: entries[windowID]?.lastAppliedFrame = actual
        case _?: break
        }
    }

    public consuming func removing(_ windowID: WindowID) -> Self {
        entries[windowID] = nil
        return self
    }

    // --- [DISPLAY_MAPPING]

    public func initialFrame(for windowID: WindowID, mappedTo display: DisplayFrame) -> CGRect? {
        entries[windowID].map { entry in DisplayFrame.denormalizedRect(DisplayFrame.normalizedRect(entry.initialFrame, within: entry.initialDisplayBounds), within: display.usableBounds) }
    }
}

extension WindowLedger: Codable where WindowID: Codable {
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(entries: fields.decode([WindowID: LedgerEntry].self, forKey: .entries), undoDepth: fields.decodeIfPresent(Int.self, forKey: .undoDepth))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    fileprivate mutating func push(_ elements: some Sequence<Element>, keeping depth: Int) {
        append(contentsOf: elements)
        removeFirst(Swift.max(0, count - depth))
    }
}
