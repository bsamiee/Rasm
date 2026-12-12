package import AppKit
package import CoreGraphics
internal import CasePathsCore
internal import Desktop
internal import Encoding
package import Errors
internal import Files
package import Foundation
package import IdentifiedCollections
internal import PrivateSPI
internal import Synchronization
package import System
internal import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

package enum ParkPolicy: Equatable, Sendable {
    case automatic(level: Int32 = 400, peek: Double = 1)
    case unmanagedSpace(level: Int32 = 400)
    case offscreenCorner(peek: Double = 1)
}

// --- [MODELS] --------------------------------------------------------------------------

package struct ParkedWindowEntry: Codable, Hashable, Identifiable, Sendable {
    package enum Placement: Codable, Hashable, Sendable {
        case space(id: UInt64, restore: UInt64)
        case offscreen(frame: CGRect)

        fileprivate var parkSpaceID: UInt64? {
            switch self {
            case .space(let id, _): id
            case .offscreen: nil
            }
        }
    }

    package let id: CGWindowID
    package let placement: Placement
    package let originalFrame: CGRect
    package let parkedAt: Date
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct UnmanagedSpaceClient: Sendable {
    var space: @Sendable (CGWindowID) -> UInt64? = { _ in nil }
    var create: @Sendable (Int32) throws(DomainError<WindowServerReason>) -> UInt64
    var destroy: @Sendable (UInt64) throws(DomainError<WindowServerReason>) -> Void
    var move: @Sendable (CGWindowID, UInt64) throws(DomainError<WindowServerReason>) -> Void
    var restoreFrame: @Sendable (CGWindowID, CGRect) throws(DomainError<WindowServerReason>) -> Void
    var displays: @Sendable () throws(DomainError<WindowServerReason>) -> [CGRect] = { [] }
    var now: @Sendable () -> Date = Date.init

    package static func live(_ connection: ServerConnection, accessor: AXWindowAccess) -> Self {
        let writer = FrameWriter(accessor: accessor, policy: FrameWritePolicy(verifyReadBack: true))
        return Self(
            space: { windowID in connection.spaceIDs(for: windowID).first },
            create: { level throws(DomainError<WindowServerReason>) in
                var spaceID: UInt64 = 0
                try DomainError<WindowServerReason>.check(unsafe rasm_sls_space_create(connection.sharedConnectionID, 1, level, &spaceID), subject: "SLSSpaceCreate")
                return spaceID
            },
            destroy: { spaceID throws(DomainError<WindowServerReason>) in
                try DomainError<WindowServerReason>.check(rasm_sls_space_destroy(connection.sharedConnectionID, spaceID), subject: "SLSSpaceDestroy(\(spaceID))")
            },
            move: { windowID, spaceID throws(DomainError<WindowServerReason>) in
                try DomainError<WindowServerReason>.check(
                    rasm_sls_space_windows_add_and_remove(connection.sharedConnectionID, spaceID, [windowID].span, 0x7) ? .success : .cannotComplete,
                    subject: "SLSSpaceAddWindowsAndRemoveFromSpaces(\(windowID), \(spaceID))")
            },
            restoreFrame: { windowID, frame throws(DomainError<WindowServerReason>) in
                let pid: pid_t =
                    switch connection.window(id: windowID, reading: []) {
                    case let window?: window.ownerPID
                    case nil: throw .init(subject: "window \(windowID)", reason: .absent)
                    }
                _ = try writer.write(frame, to: windowID, pid: pid)
            }, displays: { () throws(DomainError<WindowServerReason>) in try DomainError<WindowServerReason>.catching(subject: "active displays") { try Display.list().map(\.bounds) } })
    }
}

package final class UnmanagedSpaceRegistry: Sendable {
    // --- [STATE]

    private struct State {
        var space: UInt64?
        var entries: IdentifiedArrayOf<ParkedWindowEntry> = []
    }

    private let client: UnmanagedSpaceClient
    private let policy: ParkPolicy
    private let journal: AtomicJournal<ParkedWindowEntry>?
    private let state = Mutex(State())

    package var parked: IdentifiedArrayOf<ParkedWindowEntry> { state.withLock(\.entries) }

    // --- [INITIALIZATION]

    package init(client: UnmanagedSpaceClient, policy: ParkPolicy = .automatic(), stateDirectory: FilePath? = nil) {
        self.client = client
        self.policy = policy
        journal = stateDirectory.map { directory in
            AtomicJournal(path: directory.appending("spaces-journal.json"), encoder: JSONLines.encoder(keyOrder: .sorted, dates: .iso8601), decoder: JSONLines.decoder(dates: .iso8601))
        }
    }

    deinit { _ = Result { () throws(DomainError<WindowServerReason>) in try shutdown() } }

    // --- [PARKING]

    package func park(windowID: CGWindowID, originalFrame: CGRect, displayBounds: CGRect, currentSpaceID: UInt64? = nil) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry {
        let restoreSpaceID = currentSpaceID ?? client.space(windowID)
        return try state.withLock { current throws(DomainError<WindowServerReason>) -> ParkedWindowEntry in
            switch (current.entries[id: windowID], policy) {
            case (let prior?, _): prior
            case (nil, .offscreenCorner(let peek)): try parkOffscreen(windowID, frame: originalFrame, display: displayBounds, peek: peek, in: &current)
            case (nil, .unmanagedSpace(let level)): try parkInSpace(windowID, frame: originalFrame, restoring: restoreSpaceID, level: level, in: &current)
            case (nil, .automatic(let level, let peek)):
                switch Result(catching: { () throws(DomainError<WindowServerReason>) in try parkInSpace(windowID, frame: originalFrame, restoring: restoreSpaceID, level: level, in: &current) }) {
                case .success(let entry): entry
                case .failure(let error) where error.reason.is(\.windowServer): try parkOffscreen(windowID, frame: originalFrame, display: displayBounds, peek: peek, in: &current)
                case .failure(let error): throw error
                }
            }
        }
    }

    package func unpark(windowID: CGWindowID, targetSpaceID: UInt64? = nil) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry? {
        try state.withLock { current throws(DomainError<WindowServerReason>) -> ParkedWindowEntry? in
            let settled = try settle(current.entries[id: windowID].map { entry in [entry] } ?? [], to: targetSpaceID, in: &current)
            return switch settled.failures.first {
            case let failure?: throw failure
            case nil: settled.restored.first
            }
        }
    }

    private func parkInSpace(
        _ windowID: CGWindowID, frame: CGRect, restoring restoreSpaceID: UInt64?, level: Int32, in current: inout State
    ) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry {
        let restore: UInt64 =
            switch restoreSpaceID {
            case nil, 0: throw .init(CGError.cannotComplete, subject: "resolve restore space for window \(windowID)")
            case let id?: id
            }
        let space: UInt64 =
            switch current.space {
            case let id?: id
            case nil: try client.create(level)
            }
        current.space = space
        let entry = ParkedWindowEntry(id: windowID, placement: .space(id: space, restore: restore), originalFrame: frame, parkedAt: client.now())
        try commit(current.entries + CollectionOfOne(entry), in: &current)
        let moved = Result { () throws(DomainError<WindowServerReason>) in try client.move(windowID, space) }.map { entry }
        _ = try moved[case: \.failure].map { _ throws(DomainError<WindowServerReason>) in try commit(current.entries.filter { other in other.id != windowID }, in: &current) }
        return try moved.get()
    }

    private func parkOffscreen(_ windowID: CGWindowID, frame: CGRect, display: CGRect, peek: Double, in current: inout State) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry {
        let others = try client.displays().filter { bounds in bounds != display }
        let inset = max(0, peek)
        let corner = CGRect(origin: CGPoint(x: display.maxX - inset, y: display.maxY - inset), size: frame.size)
        let centered = CGRect(origin: CGPoint(x: display.midX - frame.width / 2, y: display.midY - frame.height / 2), size: frame.size)
        let hidden = others.contains { bounds in bounds.intersects(corner) } ? centered.parked(beyond: .right, of: display, peek: max(1, inset), avoiding: others) : corner
        let entry = ParkedWindowEntry(id: windowID, placement: .offscreen(frame: hidden), originalFrame: frame, parkedAt: client.now())
        try commit(current.entries + CollectionOfOne(entry), in: &current)
        return entry
    }

    // --- [RECOVERY]

    package func recoverPendingJournal(targetSpaceID: UInt64? = nil) throws(DomainError<WindowServerReason>) -> [ParkedWindowEntry] {
        try state.withLock { current throws(DomainError<WindowServerReason>) -> [ParkedWindowEntry] in
            let pending: [ParkedWindowEntry] =
                switch journal {
                case let journal?: try DomainError<WindowServerReason>.catching(subject: journal.path.string) { try journal.load() }
                case nil: []
                }
            current.entries = IdentifiedArray(current.entries.elements + pending) { existing, _ in existing }
            return try settle(current.entries, to: targetSpaceID, in: &current).restored
        }
    }

    package func shutdown() throws(DomainError<WindowServerReason>) {
        try state.withLock { current throws(DomainError<WindowServerReason>) in
            let failures = try settle(current.entries, to: nil, in: &current).failures
            let active = current.space.map { space in [space] } ?? []
            try release(active, in: &current)
            switch failures {
            case []: ()
            case let failures: throw .init(subject: "restore parked windows during shutdown", reason: .attempts(failures))
            }
        }
    }

    private func settle(
        _ entries: some Sequence<ParkedWindowEntry>, to targetSpaceID: UInt64?, in current: inout State
    ) throws(DomainError<WindowServerReason>) -> (restored: [ParkedWindowEntry], failures: [DomainError<WindowServerReason>]) {
        let outcomes = entries.map { (entry: ParkedWindowEntry) -> Result<ParkedWindowEntry, DomainError<WindowServerReason>> in
            Result { () throws(DomainError<WindowServerReason>) in
                switch entry.placement {
                case .space(let space, let restore) where (targetSpaceID ?? restore) == space: throw .init(subject: "restore window \(entry.id) to its parking space", reason: .refused)
                case .space(_, let restore): try client.move(entry.id, targetSpaceID ?? restore)
                case .offscreen: try client.restoreFrame(entry.id, entry.originalFrame)
                }
            }.map { entry }
        }
        let restored = outcomes.compactMap { outcome in outcome[case: \.success] }
        let restoredIDs = Set(restored.map(\.id))
        let active = current.space
        try commit(current.entries.filter { entry in !restoredIDs.contains(entry.id) }, in: &current)
        try release(restored.compactMap(\.placement.parkSpaceID).filter { space in space != active }, in: &current)
        return (restored, outcomes.compactMap { outcome in outcome[case: \.failure] })
    }

    private func release(_ spaces: [UInt64], in current: inout State) throws(DomainError<WindowServerReason>) {
        let released = Set(spaces).subtracting(current.entries.compactMap(\.placement.parkSpaceID))
        _ = try released.map { space throws(DomainError<WindowServerReason>) in try client.destroy(space) }
        current.space = current.space.flatMap { space in released.contains(space) ? nil : space }
    }

    // --- [JOURNAL]

    private func commit(_ entries: IdentifiedArrayOf<ParkedWindowEntry>, in current: inout State) throws(DomainError<WindowServerReason>) {
        _ = try (entries == current.entries ? nil : journal).map { journal throws(DomainError<WindowServerReason>) in
            try DomainError<WindowServerReason>.catching(subject: journal.path.string) { try journal.save(entries.elements) }
        }
        current.entries = entries
    }
}

package struct LockScreenSpace: ~Copyable, Sendable {
    private let space: rasm_sls_unmanaged_space

    package var spaceID: UInt64 { space.space_id }

    package init(connectionID: Int32? = nil, level: Int32 = 400, options: UInt32 = 1) throws(DomainError<WindowServerReason>) {
        var created = rasm_sls_unmanaged_space()
        let status = unsafe rasm_sls_unmanaged_space_create(try SkyLightRegistry.connectionID(connectionID), options, level, &created)
        space =
            switch (status, created.space_id) {
            case (.success, 1...): created
            case (.success, _): throw DomainError<WindowServerReason>(CGError.failure, subject: "SLSSpaceCreate")
            case (let failed, _): throw DomainError<WindowServerReason>(failed, subject: "SLSSpaceCreate")
            }
    }

    @discardableResult package func bind(_ windowIDs: some Sequence<CGWindowID>, options: UInt32 = 7) -> Bool {
        let bound = windowIDs.filter { windowID in windowID != kCGNullWindowID }
        return !bound.isEmpty && rasm_sls_space_windows_add_and_remove(space.connection, space.space_id, bound.span, options)
    }

    @MainActor @discardableResult package func bind(_ window: NSWindow, options: UInt32 = 7) -> Bool { bind(CGWindowID(exactly: window.windowNumber).map { [$0] } ?? [], options: options) }
}
