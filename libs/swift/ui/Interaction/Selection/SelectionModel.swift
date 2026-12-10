internal import Observation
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
            effectiveLimit.flatMap { limit in
                limit < selectedIDs.count ? Set(selectedIDs.prefix(limit)) : nil
            } ?? selectedIDs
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
        selectedIDs.contains(id) || (selectionLimit.map { selectedIDs.count < $0 } ?? true)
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
        let range: Set<ID>? =
            switch (allowsMultipleSelection, shift, anchorID ?? focusID) {
                case (true, true, let anchor?):
                    rangeSelection(from: anchor, to: id, in: orderedIDs, preserving: command ? selectedIDs : [])
                default: nil
            }
        (selectedIDs, anchorID) =
            switch (allowsMultipleSelection, shift, command, range) {
                case (true, true, _, let range?): (range, anchorID)
                case (true, false, true, _) where selectedIDs.contains(id):
                    (allowsEmptySelection || selectedIDs.count > 1 ? selectedIDs.subtracting([id]) : selectedIDs, anchorID)
                case (true, false, true, _) where canSelect(id): (selectedIDs.union([id]), id)
                case (true, false, true, _): (selectedIDs, anchorID)
                case (false, _, true, _) where selectedIDs == [id] && allowsEmptySelection: ([], anchorID)
                default: ([id], id)
            }
        focusID = id
        return disposition
    }

    public func extendSelection(to id: ID, in orderedIDs: [ID]) {
        let anchor = anchorID ?? focusID ?? id
        let range = allowsMultipleSelection ? rangeSelection(from: anchor, to: id, in: orderedIDs, preserving: []) : nil
        selectedIDs = range ?? [id]
        anchorID = range == nil ? id : anchor
        focusID = id
    }

    public func replaceSelection(with ids: Set<ID>) {
        let limit = allowsMultipleSelection ? selectionLimit : 1
        let updated = limit.map { Set(ids.prefix($0)) } ?? ids
        selectedIDs =
            !allowsEmptySelection && updated.isEmpty
            ? (focusID ?? anchorID).map { Set([$0]) } ?? updated
            : updated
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

    private func rangeSelection(from anchor: ID, to target: ID, in orderedIDs: [ID], preserving existing: Set<ID>) -> Set<ID>? {
        guard let anchorIndex = orderedIDs.firstIndex(of: anchor),
            let targetIndex = orderedIDs.firstIndex(of: target)
        else { return nil }
        let range =
            anchorIndex <= targetIndex
            ? Array(orderedIDs[anchorIndex...targetIndex])
            : Array(orderedIDs[targetIndex...anchorIndex].reversed())
        let remainingCapacity = selectionLimit.map { max(0, $0 - existing.count) } ?? range.count
        return existing.union(range.lazy.filter { !existing.contains($0) }.prefix(remainingCapacity))
    }
}
