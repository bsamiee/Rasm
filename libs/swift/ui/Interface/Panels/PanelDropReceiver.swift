internal import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

final class PanelDropReceiver: NSView {
    struct Handling {
        let accepts: @MainActor (any NSDraggingInfo) -> NSDragOperation
        let updates: (@MainActor (any NSDraggingInfo) -> NSDragOperation)?
        let performs: @MainActor (any NSDraggingInfo) -> Bool
        let onEnd: (@MainActor (Int, Bool) -> Void)?
    }

    @MainActor private final class Drag {
        let sequence: Int
        let handling: Handling
        var operation: NSDragOperation = []
        private(set) var pin: NotchSurfacePin?

        init(sequence: Int, handling: Handling) { (self.sequence, self.handling) = (sequence, handling) }

        func hold(_ next: NotchSurfacePin?, releasing refreshPointer: () -> Void) {
            refreshPointer()
            pin = next
        }

        func finish(isAccepted: Bool, releasing refreshPointer: () -> Void) {
            hold(nil, releasing: refreshPointer)
            handling.onEnd?(sequence, isAccepted)
        }
    }

    private var handling: Handling?
    private var drag: Drag?
    private let holdOpen: @MainActor () -> NotchSurfacePin?
    private let refreshPointer: @MainActor () -> Void

    init(frame: CGRect, holdOpen: @escaping @MainActor () -> NotchSurfacePin?, refreshPointer: @escaping @MainActor () -> Void) {
        (self.holdOpen, self.refreshPointer) = (holdOpen, refreshPointer)
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
    }

    required init?(coder _: NSCoder) { nil }

    func install(_ next: Handling, for types: [NSPasteboard.PasteboardType]) {
        let interrupted = retire(sequence: nil)
        handling = next
        unregisterDraggedTypes()
        registerForDraggedTypes(types)
        interrupted?.finish(isAccepted: false, releasing: refreshPointer)
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        finishDrag()
        drag = handling.map { Drag(sequence: sender.draggingSequenceNumber, handling: $0) }
        return admit(sender, by: \.accepts)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { admit(sender) { handling in handling.updates ?? handling.accepts } }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { finishDrag(sequence: sender?.draggingSequenceNumber) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { finishDrag(sequence: sender.draggingSequenceNumber) }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let released = retire(sequence: sender.draggingSequenceNumber)
        let isAdmitted = released.map { drag in !drag.operation.isEmpty && sender.draggingSourceOperationMask.isSuperset(of: drag.operation) } == true
        let isAccepted = isAdmitted && released?.handling.performs(sender) == true
        released?.finish(isAccepted: isAccepted, releasing: refreshPointer)
        return isAccepted
    }

    func finishDrag(sequence: Int? = nil) { retire(sequence: sequence)?.finish(isAccepted: false, releasing: refreshPointer) }

    private func admit(_ sender: any NSDraggingInfo, by decision: (Handling) -> @MainActor (any NSDraggingInfo) -> NSDragOperation) -> NSDragOperation {
        let current = drag.flatMap { drag in drag.sequence == sender.draggingSequenceNumber ? drag : nil }
        let operation = current.map { drag in decision(drag.handling)(sender).single(in: sender.draggingSourceOperationMask) } ?? []
        let pin = operation.isEmpty || current !== drag ? nil : current?.pin ?? holdOpen()
        let isHeld = current != nil && current === drag
        current?.operation = operation
        current?.hold(isHeld ? pin : nil, releasing: refreshPointer)
        return isHeld ? operation : []
    }

    private func retire(sequence: Int?) -> Drag? {
        let retired = drag.flatMap { drag in sequence == nil || drag.sequence == sequence ? drag : nil }
        drag = retired == nil ? drag : nil
        return retired
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSDragOperation {
    fileprivate func single(in mask: Self) -> Self {
        let eligible = intersection(mask)
        return eligible.rawValue.nonzeroBitCount == 1 ? eligible : []
    }
}
