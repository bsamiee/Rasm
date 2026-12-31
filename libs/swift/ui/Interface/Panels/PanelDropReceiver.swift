internal import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

final class PanelDropReceiver: NSView {
    struct Handling {
        let accepts: @MainActor (any NSDraggingInfo) -> NSDragOperation
        let updates: (@MainActor (any NSDraggingInfo) -> NSDragOperation)?
        let performs: @MainActor (any NSDraggingInfo) -> Bool
        let onEnd: (@MainActor (Int, Bool) -> Void)?
    }

    private final class Claim {
        let sequence: Int
        let handling: Handling
        var operation: NSDragOperation = []
        var pin: NotchSurfacePin?

        init(sequence: Int, handling: Handling) { (self.sequence, self.handling) = (sequence, handling) }
    }

    private var handling: Reference<Handling>?
    private var claim: Claim?
    private let holdOpen: @MainActor () -> NotchSurfacePin?
    private let refreshPointer: @MainActor () -> Void

    init(frame: CGRect, holdOpen: @escaping @MainActor () -> NotchSurfacePin?, refreshPointer: @escaping @MainActor () -> Void) {
        (self.holdOpen, self.refreshPointer) = (holdOpen, refreshPointer)
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
    }

    required init?(coder _: NSCoder) { nil }

    func install(_ next: Handling, for types: [NSPasteboard.PasteboardType]) {
        handling = nil
        finishDrag()
        switch handling {
        case .some: ()
        case nil:
            handling = Reference(next)
            unregisterDraggedTypes()
            registerForDraggedTypes(types)
        }
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let installation = handling
        finishDrag()
        switch installation {
        case let current? where current === handling && claim == nil:
            claim = Claim(sequence: sender.draggingSequenceNumber, handling: current.value)
            return admit(sender, by: \.accepts)
        case .some, nil: return []
        }
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { admit(sender) { handling in handling.updates ?? handling.accepts } }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { finishDrag(sequence: sender?.draggingSequenceNumber) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { finishDrag(sequence: sender.draggingSequenceNumber) }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let released = retire(sequence: sender.draggingSequenceNumber)
        let isAdmitted = released.map { claim in !claim.operation.isEmpty && sender.draggingSourceOperationMask.isSuperset(of: claim.operation) } == true
        let isAccepted = isAdmitted && released?.handling.performs(sender) == true
        end(released, isAccepted: isAccepted)
        return isAccepted
    }

    func finishDrag(sequence: Int? = nil) { end(retire(sequence: sequence), isAccepted: false) }

    private func admit(_ sender: any NSDraggingInfo, by decision: (Handling) -> @MainActor (any NSDraggingInfo) -> NSDragOperation) -> NSDragOperation {
        let current = claim.flatMap { claim in claim.sequence == sender.draggingSequenceNumber ? claim : nil }
        let operation = current.map { claim in decision(claim.handling)(sender).single(in: sender.draggingSourceOperationMask) } ?? []
        switch current {
        case let current? where current === claim:
            current.operation = operation
            let pin = operation.isEmpty ? nil : current.pin ?? holdOpen()
            let released = exchange(&current.pin, with: current === claim ? pin : nil)
            switch released {
            case let released? where released !== current.pin:
                refreshPointer()
                released.invalidate()
            case .some, nil: ()
            }
            return current === claim ? operation : []
        case .some, nil: return []
        }
    }

    private func retire(sequence: Int?) -> Claim? {
        let retired = claim.flatMap { claim in sequence == nil || claim.sequence == sequence ? claim : nil }
        claim = retired == nil ? claim : nil
        return retired
    }

    private func end(_ claim: Claim?, isAccepted: Bool) {
        switch claim {
        case let claim?:
            refreshPointer()
            claim.pin = nil
            claim.handling.onEnd?(claim.sequence, isAccepted)
        case nil: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSDragOperation {
    fileprivate func single(in mask: Self) -> Self {
        let eligible = intersection(mask)
        return eligible.rawValue.nonzeroBitCount == 1 ? eligible : []
    }
}
