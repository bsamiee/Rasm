import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SelectionClickDisposition: Equatable, Hashable, Sendable {
    case ignore
    case select
    case activate
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class SelectionModel<ID: Hashable & Sendable> {
    // --- [STATE]

    public private(set) var selectedIDs: Set<ID>
    public private(set) var anchorID: ID?
    public private(set) var focusID: ID?

    public let selectionLimit: Int?
    public let allowsMultipleSelection: Bool
    public let allowsEmptySelection: Bool

    public init(
        selectedIDs: Set<ID> = [],
        selectionLimit: Int? = nil,
        allowsMultipleSelection: Bool = true,
        allowsEmptySelection: Bool = true,
    ) {
        let normalizedLimit = selectionLimit.flatMap { limit in limit > 0 ? limit : nil }
        self.selectionLimit = normalizedLimit
        self.allowsMultipleSelection = allowsMultipleSelection
        self.allowsEmptySelection = allowsEmptySelection
        let effectiveLimit = allowsMultipleSelection ? normalizedLimit : 1
        self.selectedIDs =
            if let effectiveLimit, selectedIDs.count > effectiveLimit {
                Set(selectedIDs.prefix(effectiveLimit))
            } else {
                selectedIDs
            }
        self.anchorID = self.selectedIDs.first
        self.focusID = self.selectedIDs.first
    }

    // --- [QUERIES]

    public static func clickDisposition(isWindowActive: Bool, clickCount: Int) -> SelectionClickDisposition {
        switch (isWindowActive, clickCount) {
            case (false, 2): .ignore
            case (true, let count) where count >= 2: .activate
            default: .select
        }
    }

    public func isSelected(_ id: ID) -> Bool {
        selectedIDs.contains(id)
    }

    public func canSelect(_ id: ID) -> Bool {
        if selectedIDs.contains(id) { return true }
        guard let selectionLimit else { return true }
        return selectedIDs.count < selectionLimit
    }

    // --- [MUTATIONS]

    @discardableResult
    public func handleClick(
        on id: ID,
        in orderedIDs: [ID],
        modifiers: EventModifiers = [],
        isWindowActive: Bool = true,
        clickCount: Int = 1,
    ) -> SelectionClickDisposition {
        let disposition = Self.clickDisposition(isWindowActive: isWindowActive, clickCount: clickCount)
        guard disposition != .ignore else { return .ignore }

        let shift = modifiers.contains(.shift)
        let command = modifiers.contains(.command)
        switch (allowsMultipleSelection, shift, command) {
            case (true, true, _):
                if let anchor = anchorID ?? focusID,
                    let anchorIndex = orderedIDs.firstIndex(of: anchor),
                    let targetIndex = orderedIDs.firstIndex(of: id)
                {
                    applyRange(Self.orderedRange(from: anchorIndex, to: targetIndex, in: orderedIDs), preserving: command ? selectedIDs : [])
                } else {
                    selectedIDs = [id]
                    anchorID = id
                }
            case (true, false, true) where selectedIDs.contains(id):
                if allowsEmptySelection || selectedIDs.count > 1 {
                    selectedIDs.remove(id)
                }
            case (true, false, true):
                if canSelect(id) {
                    selectedIDs.insert(id)
                    anchorID = id
                }
            case (false, _, true) where selectedIDs == [id] && allowsEmptySelection:
                selectedIDs.removeAll()
            default:
                selectedIDs = [id]
                anchorID = id
        }
        focusID = id
        return disposition
    }

    public func extendSelection(to id: ID, in orderedIDs: [ID]) {
        guard allowsMultipleSelection else {
            selectedIDs = [id]
            anchorID = id
            focusID = id
            return
        }
        let anchor = anchorID ?? focusID ?? id
        guard let anchorIndex = orderedIDs.firstIndex(of: anchor),
            let targetIndex = orderedIDs.firstIndex(of: id)
        else {
            selectedIDs = [id]
            anchorID = id
            focusID = id
            return
        }
        applyRange(Self.orderedRange(from: anchorIndex, to: targetIndex, in: orderedIDs), preserving: [])
        anchorID = anchor
        focusID = id
    }

    public func replaceSelection(with ids: Set<ID>) {
        let updated: Set<ID> =
            if !allowsMultipleSelection {
                Set(ids.prefix(1))
            } else if let selectionLimit {
                Set(ids.prefix(selectionLimit))
            } else {
                ids
            }
        selectedIDs = updated
        if !allowsEmptySelection, selectedIDs.isEmpty, let fallback = focusID ?? anchorID {
            selectedIDs = [fallback]
        }
        if let anchorID, !selectedIDs.contains(anchorID) {
            self.anchorID = selectedIDs.first
        }
    }

    public func selectAll(in orderedIDs: [ID]) {
        guard allowsMultipleSelection else { return }
        let limited = selectionLimit.map { limit in orderedIDs.prefix(limit) } ?? orderedIDs[...]
        selectedIDs = Set(limited)
        anchorID = orderedIDs.first
        focusID = orderedIDs.last
    }

    public func deselectAll() {
        guard allowsEmptySelection else { return }
        selectedIDs.removeAll()
        anchorID = nil
    }

    public func reconcile(validIDs: Set<ID>) {
        selectedIDs.formIntersection(validIDs)
        if let anchorID, !validIDs.contains(anchorID) {
            self.anchorID = selectedIDs.first
        }
        if let focusID, !validIDs.contains(focusID) {
            self.focusID = selectedIDs.first
        }
    }

    private static func orderedRange(from anchorIndex: Int, to targetIndex: Int, in orderedIDs: [ID]) -> [ID] {
        anchorIndex <= targetIndex
            ? Array(orderedIDs[anchorIndex...targetIndex])
            : Array(orderedIDs[targetIndex...anchorIndex].reversed())
    }

    private func applyRange(_ rangeIDs: [ID], preserving existing: Set<ID>) {
        guard let selectionLimit else {
            selectedIDs = existing.union(rangeIDs)
            return
        }
        let remainingCapacity = max(0, selectionLimit - existing.count)
        let additions = rangeIDs.filter { id in !existing.contains(id) }.prefix(remainingCapacity)
        selectedIDs = existing.union(additions)
    }
}
