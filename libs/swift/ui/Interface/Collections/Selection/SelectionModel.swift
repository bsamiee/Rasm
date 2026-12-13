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

    public init(selectedIDs: [ID] = [], selectionLimit: Int? = nil, allowsMultipleSelection: Bool = true, allowsEmptySelection: Bool = true) {
        let normalizedLimit = selectionLimit.flatMap { $0 > 0 ? $0 : nil }
        self.selectionLimit = normalizedLimit
        self.allowsMultipleSelection = allowsMultipleSelection
        self.allowsEmptySelection = allowsEmptySelection
        let effectiveLimit = allowsMultipleSelection ? normalizedLimit ?? .max : 1
        let initial = Set(selectedIDs.lazy.uniqued().prefix(effectiveLimit))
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
        orderedIDs.firstIndex(of: id).map { index in handleClick(at: index, in: orderedIDs, anchor: nil, modifiers: modifiers, isWindowActive: isWindowActive, clickCount: clickCount) } ?? .ignore
    }

    @discardableResult func handleClick<Rows: RandomAccessCollection>(
        at index: Int, in orderedIDs: Rows, anchor: Int?, modifiers: EventModifiers = [], isWindowActive: Bool = true, clickCount: Int = 1
    ) -> SelectionClickDisposition where Rows.Index == Int, Rows.Element == ID {
        switch (Self.clickDisposition(isWindowActive: isWindowActive, clickCount: clickCount), orderedIDs.indices.contains(index)) {
        case (.ignore, _), (_, false): return .ignore
        case (let disposition, true):
            let id = orderedIDs[index]
            let extends = modifiers.contains(.shift)
            let toggles = modifiers.contains(.command)
            let range = (allowsMultipleSelection && extends ? (anchorID ?? focusID) : nil).flatMap { key in
                let start = anchor.flatMap { orderedIDs.indices.contains($0) && orderedIDs[$0] == key ? $0 : nil } ?? orderedIDs.firstIndex(of: key)
                return start.map { (ids: rangeSelection(from: $0, to: index, in: orderedIDs, preserving: toggles ? selectedIDs : []), anchor: key) }
            }
            (selectedIDs, anchorID) =
                switch (range, toggles, allowsMultipleSelection, isSelected(id)) {
                case (let range?, _, _, _): (range.ids, range.anchor)
                case (nil, true, _, true) where allowsEmptySelection || selectedIDs.count > 1:
                    (selectedIDs.subtracting([id]), anchorID == id ? orderedIDs.first { $0 != id && selectedIDs.contains($0) } : anchorID)
                case (nil, true, _, true): (selectedIDs, anchorID)
                case (nil, true, true, false) where canSelect(id): (selectedIDs.union([id]), id)
                case (nil, true, true, false): (selectedIDs, anchorID)
                default: ([id], id)
                }
            focusID = id
            return disposition
        }
    }

    public func extendSelection(to id: ID, in orderedIDs: [ID]) {
        switch orderedIDs.firstIndex(of: id) {
        case let target?:
            let anchor = anchorID ?? focusID ?? id
            let start = allowsMultipleSelection ? orderedIDs.firstIndex(of: anchor) : nil
            let range = start.map { rangeSelection(from: $0, to: target, in: orderedIDs, preserving: []) }
            (selectedIDs, anchorID, focusID) = (range ?? [id], start == nil ? id : anchor, id)
        case nil: break
        }
    }

    public func replaceSelection(with ids: [ID]) {
        let available = Set(ids)
        let preferred = [focusID, anchorID].compacted().filter(available.contains)
        let ordered = chain(preferred, chain(ids.lazy.filter(selectedIDs.contains), ids)).uniqued()
        let updated = Set(ordered.prefix(capacity))
        let fallback = (focusID ?? anchorID).map { Set([$0]) } ?? selectedIDs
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

    public func reconcile(validIDs: [ID]) {
        let available = Set(validIDs)
        let retained = selectedIDs.intersection(available)
        let anchor = anchorID.flatMap { available.contains($0) ? $0 : nil }
        let focus = focusID.flatMap { available.contains($0) ? $0 : nil }
        let fallback = (focus ?? anchor ?? validIDs.first).map { Set([$0]) } ?? []
        let selection = retained.isEmpty && !allowsEmptySelection ? fallback : retained
        let surviving = selection.count == 1 ? selection.first : nil
        (selectedIDs, anchorID, focusID) = (selection, anchor ?? surviving, focus ?? surviving)
    }

    private func rangeSelection<Rows: RandomAccessCollection>(from anchor: Int, to target: Int, in orderedIDs: Rows, preserving existing: Set<ID>) -> Set<ID>
    where Rows.Index == Int, Rows.Element == ID {
        let positions = stride(from: anchor, through: target, by: anchor <= target ? 1 : -1)
        let additions = positions.lazy.map { orderedIDs[$0] }.filter { !existing.contains($0) }.uniqued().prefix(max(0, capacity - existing.count))
        return existing.union(additions)
    }
}
