internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import System
internal import Trust
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension InstanceState.Window {
    // --- [PROJECTION]

    private static let orderedInAttributeBit: UInt32 = 1 << 1

    private init(_ record: WindowRecord, spaceByID: [UInt64: Space]) {
        let spaces = record.spaceIDs.compactMap { id in spaceByID[id] }
        let orderedIn = (record.attributes & Self.orderedInAttributeBit) != 0
        let onCurrentSpace = spaces.isEmpty || spaces.contains(where: \.shown)
        let onScreen = orderedIn && onCurrentSpace && !record.tags.contains(.hidden) && !record.isMinimized
        self.init(
            owner: record.ownerPID,
            number: record.id,
            frame: record.bounds,
            layer: record.level,
            onScreen: onScreen,
            title: record.title.flatMap { text in text.isEmpty ? nil : text },
            parent: record.parentID,
            spaces: spaces,
            minimized: record.isMinimized,
            shared: !record.tags.contains(.avoidsCapture),
        )
    }

    // --- [CATALOG]

    static func described(_ number: CGWindowID, catalog: WindowCatalog) throws(DomainError<AutomationReason>) -> Self? {
        try all(.optionIncludingWindow, catalog: catalog, relativeTo: number).first
    }

    static func all(
        _ option: CGWindowListOption,
        catalog: WindowCatalog,
        relativeTo window: CGWindowID = kCGNullWindowID,
        of owner: pid_t? = nil,
        remote: Bool = false,
    ) throws(DomainError<AutomationReason>) -> [Self] {
        let records: [WindowRecord] =
            if option.contains(.optionIncludingWindow), window != kCGNullWindowID {
                catalog.window(id: window, options: [.spaces], fields: [.title]).map { record in [record] } ?? []
            } else {
                catalog.allWindows(options: [.spaces], fields: [.title])
            }
        guard !records.isEmpty else { return [] }
        let spaceByID = Self.spacesByID(from: catalog)
        let excludeDesktop = option.contains(.excludeDesktopElements)
        let onScreenOnly = option.contains(.optionOnScreenOnly)
        let desktopLevel = CGWindowLevelForKey(.desktopWindow)
        let desktopIconLevel = CGWindowLevelForKey(.desktopIconWindow)
        let nonEmpty: [WindowRecord] = records.filter { (record: WindowRecord) -> Bool in
            guard record.level >= 0, !record.bounds.isEmpty else { return false }
            return !excludeDesktop || !(record.tags.contains(.desktopPicture) || record.level == desktopLevel || record.level == desktopIconLevel)
        }
        let mapped: [Self] = nonEmpty.map { record in Self(record, spaceByID: spaceByID) }
        let listing: [Self] = onScreenOnly ? mapped.filter(\.onScreen) : mapped
        let rows: [Self] = listing.filter { row in owner.map { owner in row.owner == owner } ?? true }
        guard remote, let owner else { return rows }
        let ownedFrames = Set(rows.map(\.frame))
        let candidates = listing.filter { row in row.owner != owner && ownedFrames.contains(row.frame) }
        let servedPIDs = Set(
            try Set(candidates.map(\.owner)).map { server throws(DomainError<AutomationReason>) -> pid_t? in
                do throws(Errno) {
                    return try ProcessResponsibility.responsible(for: server) == owner ? server : nil
                } catch {
                    throw DomainError<AutomationReason>(subject: "owner of process \(server)", reason: .system(error))
                }
            }.compactMap(\.self)
        )
        let served = Dictionary(grouping: candidates.filter { row in servedPIDs.contains(row.owner) }, by: \.frame)
        return rows.map { row in
            var matched = row
            matched.remote = served[row.frame]?.first { candidate in candidate.title == row.title }?.number
            return matched
        }
    }

    private static func spacesByID(from catalog: WindowCatalog) -> [UInt64: Space] {
        let spaces = catalog.managedDisplays().flatMap { display in
            display.spaces.map { record in (record: record, display: display.displayUUID) }
        }
        return Dictionary(grouping: spaces, by: \.record.id).compactMapValues { group in
            let displays = Set(group.map(\.display))
            return group.last.map { row in
                Space(row.record, display: displays.count == 1 ? displays.first : nil)
            }
        }
    }

    // --- [CONTAINER]

    consuming func described(by container: Container?, blocking: Bool) -> Self {
        minimized = container?.minimized ?? minimized
        self.container = container?.ref
        kind = container?.kind
        document = container?.document
        prompting = container?.prompting ?? false
        presented = onScreen && !blocking && !hidden
        return self
    }
}

extension InstanceState.Activity {
    static func statusBars(in windows: [InstanceState.Window]) -> [InstanceState.Window] {
        let menuLevel: CGWindowLevel = CGWindowLevelForKey(.mainMenuWindow)
        return windows.filter { window in window.onScreen && window.layer == menuLevel }
    }

    static func statusItems(hostedIn windows: [InstanceState.Window]) throws(DomainError<AutomationReason>) -> [pid_t: Int] {
        let counts: [[pid_t: Int]] = try statusBars(in: windows).map { bar throws(DomainError<AutomationReason>) -> [pid_t: Int] in
            do throws(DomainError<AutomationReason>) {
                let shown: [AXUIElement] = try AXUIElement.application(for: bar.owner).elements(.windows).filter { window throws(DomainError<AutomationReason>) -> Bool in
                    window.drawingWindowID == bar.number
                }
                let items: [AXUIElement] = Array(try shown.map { window throws(DomainError<AutomationReason>) -> [AXUIElement] in try window.elements(.children) }.joined())
                let owners: [pid_t?] = try items.map { item throws(DomainError<AutomationReason>) -> pid_t? in try (item.elements(.children).first ?? item).process }
                return Dictionary(owners.compactMap(\.self).map { owner in (owner, 1) }, uniquingKeysWith: +)
            } catch  where error.reason.is(\.notOpen) {
                return [:]
            }
        }
        return Dictionary(counts.joined().map { entry in (entry.key, entry.value) }, uniquingKeysWith: max)
    }
}
