internal import Algorithms
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SelectionClickDisposition: Equatable, Hashable, Sendable {
    case ignore
    case select
    case activate
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class SelectionModel<ID: Hashable & Sendable> {
    // --- [STATE]

    public private(set) var selectedIDs: Set<ID>
    public private(set) var anchorID: ID?
    public private(set) var focusID: ID?

    public let selectionLimit: Int?
    public let allowsMultipleSelection: Bool
    public let allowsEmptySelection: Bool

    private var capacity: Int { allowsMultipleSelection ? selectionLimit ?? .max : 1 }

    public init(selectedIDs: Set<ID> = [], selectionLimit: Int? = nil, allowsMultipleSelection: Bool = true, allowsEmptySelection: Bool = true) {
        let normalizedLimit = selectionLimit.flatMap { $0 > 0 ? $0 : nil }
        self.selectionLimit = normalizedLimit
        self.allowsMultipleSelection = allowsMultipleSelection
        self.allowsEmptySelection = allowsEmptySelection
        let effectiveLimit = allowsMultipleSelection ? normalizedLimit ?? .max : 1
        let initial = Set(selectedIDs.prefix(effectiveLimit))
        let first = initial.count == 1 ? initial.first : nil
        self.selectedIDs = initial
        self.anchorID = first
        self.focusID = first
    }

    // --- [QUERIES]

    public static func clickDisposition(isWindowActive: Bool, clickCount: Int) -> SelectionClickDisposition {
        switch (isWindowActive, clickCount) {
        case (false, 2...): .ignore
        case (true, 2...): .activate
        default: .select
        }
    }

    public func isSelected(_ id: ID) -> Bool { selectedIDs.contains(id) }

    public func canSelect(_ id: ID) -> Bool { !allowsMultipleSelection || isSelected(id) || selectedIDs.count < capacity }

    // --- [MUTATIONS]

    @discardableResult public func handleClick(on id: ID, in orderedIDs: [ID], modifiers: EventModifiers = [], isWindowActive: Bool = true, clickCount: Int = 1) -> SelectionClickDisposition {
        switch Self.clickDisposition(isWindowActive: isWindowActive, clickCount: clickCount) {
        case .ignore: return .ignore
        case let disposition where orderedIDs.contains(id):
            let extends = modifiers.contains(.shift)
            let toggles = modifiers.contains(.command)
            let range = allowsMultipleSelection && extends ? (anchorID ?? focusID).flatMap { rangeSelection(from: $0, to: id, in: orderedIDs, preserving: toggles ? selectedIDs : []) } : nil
            (selectedIDs, anchorID) =
                switch (range, toggles, allowsMultipleSelection, isSelected(id)) {
                case let (range?, _, _, _): (range.ids, range.anchor)
                case (nil, true, _, true) where allowsEmptySelection || selectedIDs.count > 1:
                    (selectedIDs.subtracting([id]), anchorID == id ? orderedIDs.first { $0 != id && selectedIDs.contains($0) } : anchorID)
                case (nil, true, _, true): (selectedIDs, anchorID)
                case (nil, true, true, false) where canSelect(id): (selectedIDs.union([id]), id)
                case (nil, true, true, false): (selectedIDs, anchorID)
                default: ([id], id)
                }
            focusID = id
            return disposition
        case .select, .activate: return .ignore
        }
    }

    public func extendSelection(to id: ID, in orderedIDs: [ID]) {
        (orderedIDs.contains(id) ? id : nil).map { target in
            let anchor = anchorID ?? focusID ?? target
            let range = allowsMultipleSelection ? rangeSelection(from: anchor, to: target, in: orderedIDs, preserving: []) : nil
            (selectedIDs, anchorID, focusID) = (range?.ids ?? [target], range?.anchor ?? target, target)
        }
    }

    public func replaceSelection(with ids: Set<ID>) {
        let preferred = [focusID, anchorID].compacted().filter(ids.contains)
        let ordered = chain(preferred, chain(selectedIDs.intersection(ids), ids)).uniqued()
        let updated = Set(ordered.prefix(capacity))
        let fallback = (focusID ?? anchorID ?? selectedIDs.first).map { Set([$0]) } ?? []
        selectedIDs = !allowsEmptySelection && updated.isEmpty ? fallback : updated
        anchorID = anchorID.flatMap { selectedIDs.contains($0) ? $0 : nil } ?? ordered.first { selectedIDs.contains($0) }
    }

    public func selectAll(in orderedIDs: [ID]) {
        let limited = Array(orderedIDs.uniqued().prefix(capacity))
        switch (allowsMultipleSelection, limited.isEmpty && !allowsEmptySelection) {
        case (true, false): (selectedIDs, anchorID, focusID) = (Set(limited), limited.first, limited.last)
        default: break
        }
    }

    public func deselectAll() {
        selectedIDs = allowsEmptySelection ? [] : selectedIDs
        anchorID = allowsEmptySelection ? nil : anchorID
    }

    public func reconcile(validIDs: Set<ID>) {
        let selection = selectedIDs.intersection(validIDs)
        let anchor = anchorID.flatMap { validIDs.contains($0) ? $0 : nil }
        let focus = focusID.flatMap { validIDs.contains($0) ? $0 : nil }
        let surviving = selection.count == 1 ? selection.first : nil
        (selectedIDs, anchorID, focusID) = (selection, anchor ?? surviving, focus ?? surviving)
    }

    private func rangeSelection(from anchor: ID, to target: ID, in orderedIDs: [ID], preserving existing: Set<ID>) -> (ids: Set<ID>, anchor: ID)? {
        switch (orderedIDs.firstIndex(of: anchor), orderedIDs.firstIndex(of: target)) {
        case let (from?, to?):
            let positions = stride(from: from, through: to, by: from <= to ? 1 : -1)
            let additions = positions.lazy.map { orderedIDs[$0] }.filter { !existing.contains($0) }.uniqued().prefix(max(0, capacity - existing.count))
            return (existing.union(additions), anchor)
        default: return nil
        }
    }
}
