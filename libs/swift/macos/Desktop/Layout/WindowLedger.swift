internal import Algorithms
public import CoreGraphics
internal import Encoding

// --- [MODELS] --------------------------------------------------------------------------

public struct LedgerEntry: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public fileprivate(set) var initialFrame: CGRect
    public fileprivate(set) var initialDisplayBounds: CGRect
    public fileprivate(set) var lastAppliedFrame: CGRect?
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
            self[keyPath: destination].push([departed].compacted(), keeping: depth)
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
        switch previousFrame {
        case let previous? where previous == frame: ()
        case .some, nil:
            entries[windowID, default: LedgerEntry(initialFrame: previousFrame ?? frame, initialDisplayBounds: display.usableBounds, lastAppliedFrame: frame)].record(
                frame, after: previousFrame, keeping: undoDepth)
        }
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

    package mutating func settle(_ requested: CGRect, for windowID: WindowID, applied: CGRect?, previousFrame: CGRect?, restoring previous: LedgerEntry?) {
        let pending = entries[windowID]
        switch (pending != previous && pending?.lastAppliedFrame == requested, applied) {
        case (true, let actual?) where actual != previousFrame: entries[windowID]?.lastAppliedFrame = actual
        case (true, _): entries[windowID] = previous
        case (false, _): ()
        }
    }

    public consuming func removing(_ windowID: WindowID) -> Self {
        entries[windowID] = nil
        return self
    }

    // --- [DISPLAY_MAPPING]

    public func initialFrame(for windowID: WindowID, mappedTo display: DisplayFrame) -> CGRect? {
        entries[windowID].flatMap { entry in
            entry.initialDisplayBounds.isFiniteNonEmpty && display.usableBounds.isFiniteNonEmpty
                ? DisplayFrame.denormalizedRect(DisplayFrame.normalizedRect(entry.initialFrame, within: entry.initialDisplayBounds), within: display.usableBounds) : nil
        }
    }
}

extension WindowLedger: Codable where WindowID: Codable {
    private enum CodingKeys: String, CodingKey {
        case entries
        case undoDepth
        case policy
    }

    private enum PolicyKey: String, CodingKey { case maxUndoDepth }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        let depth: Int? =
            switch try fields.decodeField(forKey: .undoDepth, as: Int?.self) {
            case let stored?: stored
            case nil where fields.contains(.policy):
                try DecodingError.converting(at: fields.codingPath + [CodingKeys.policy]) { try fields.nestedContainer(keyedBy: PolicyKey.self, forKey: .policy) }.decodeField(
                    forKey: .maxUndoDepth, as: Int.self)
            case nil: nil
            }
        try self.init(entries: fields.decodeField(forKey: .entries), undoDepth: depth)
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeField(entries, forKey: .entries)
        try fields.encodeField(undoDepth, forKey: .undoDepth)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    fileprivate mutating func push(_ elements: some Sequence<Element>, keeping depth: Int) {
        append(contentsOf: elements)
        removeFirst(Swift.max(0, count - depth))
    }
}
