public import Errors
internal import CasePaths
public import CoreGraphics
internal import Desktop
internal import Files
public import Foundation
internal import PrivateSPI.SkyLightSpaces
internal import Synchronization
public import System
internal import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ParkDestination: Equatable, Sendable {
    case unmanagedSpace(spaceID: UInt64)
    case offscreenCorner(CGPoint)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ParkPolicy: Equatable, Sendable {
    public enum Strategy: Equatable, Sendable {
        case automatic(level: Int32)
        case unmanagedSpace(level: Int32)
        case offscreenCorner
    }

    public static let `default` = Self()

    public let strategy: Strategy
    public let offscreenPeekSize: Double

    public init(strategy: Strategy = .automatic(level: 400), offscreenPeekSize: Double = 1) {
        self.strategy = strategy
        self.offscreenPeekSize = max(0, offscreenPeekSize)
    }
}

public struct ParkedWindowEntry: Codable, Equatable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let windowID: CGWindowID
    public let parkSpaceID: UInt64?
    public let restoreSpaceID: UInt64?
    public let originalFrame: CGRect
    public let parkedFrame: CGRect?
    public let parkedAt: Date

    // --- [INITIALIZATION]

    public init(
        windowID: CGWindowID,
        parkSpaceID: UInt64?,
        restoreSpaceID: UInt64?,
        originalFrame: CGRect,
        parkedFrame: CGRect?,
        parkedAt: Date,
    ) {
        self.windowID = windowID
        self.parkSpaceID = parkSpaceID
        self.restoreSpaceID = restoreSpaceID
        self.originalFrame = originalFrame
        self.parkedFrame = parkedFrame
        self.parkedAt = parkedAt
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct UnmanagedSpaceClient: Sendable {
    package var isSpacesAvailable: @Sendable () -> Bool
    package var createUnmanagedSpace: @Sendable (Int32, Int32) -> UInt64?
    package var destroySpace: @Sendable (Int32, UInt64) -> Bool
    package var removeWindows: @Sendable (Int32, [CGWindowID], [UInt64]) -> Bool
    package var addAndRemoveWindows: @Sendable (Int32, [CGWindowID], UInt64, UInt32) -> Bool
    package var displayBounds: @Sendable () -> [CGRect]
    package var restoreFrame: @Sendable (CGWindowID, CGRect) -> Bool

    package init(
        isSpacesAvailable: @escaping @Sendable () -> Bool = { false },
        createUnmanagedSpace: @escaping @Sendable (Int32, Int32) -> UInt64? = { _, _ in nil },
        destroySpace: @escaping @Sendable (Int32, UInt64) -> Bool = { _, _ in false },
        removeWindows: @escaping @Sendable (Int32, [CGWindowID], [UInt64]) -> Bool = { _, _, _ in false },
        addAndRemoveWindows: @escaping @Sendable (Int32, [CGWindowID], UInt64, UInt32) -> Bool = { _, _, _, _ in false },
        displayBounds: @escaping @Sendable () -> [CGRect] = { [] },
        restoreFrame: @escaping @Sendable (CGWindowID, CGRect) -> Bool = { _, _ in false },
    ) {
        self.isSpacesAvailable = isSpacesAvailable
        self.createUnmanagedSpace = createUnmanagedSpace
        self.destroySpace = destroySpace
        self.removeWindows = removeWindows
        self.addAndRemoveWindows = addAndRemoveWindows
        self.displayBounds = displayBounds
        self.restoreFrame = restoreFrame
    }
}

private enum OwnedUnmanagedSpace: ~Copyable {
    case live(SLSUnmanagedSpace)
    case injected(UInt64)

    var id: UInt64 {
        switch self {
            case .live(let space): space.space_id
            case .injected(let id): id
        }
    }
}

public final class UnmanagedSpaceRegistry: Sendable {
    // --- [STATE]

    private struct RegistryState: ~Copyable {
        var parkSpace: OwnedUnmanagedSpace?
        var entries: [CGWindowID: ParkedWindowEntry] = [:]
    }

    private let connection: ServerConnection
    private let client: UnmanagedSpaceClient?
    private let catalog: WindowCatalog
    private let policy: ParkPolicy
    private let journal: AtomicJournal<ParkedWindowEntry>?
    private let now: @Sendable () -> Date
    private let state = Mutex(RegistryState())

    // --- [INITIALIZATION]

    public init(
        connection: ServerConnection,
        policy: ParkPolicy = .default,
        stateDirectory: FilePath? = nil,
    ) {
        self.connection = connection
        self.client = nil
        self.catalog = WindowCatalog(connection: connection)
        self.policy = policy
        self.journal = stateDirectory.map { directory in AtomicJournal(path: directory.appending("spaces-journal.json")) }
        self.now = Date.init
    }

    package init(
        connection: ServerConnection,
        client: UnmanagedSpaceClient,
        policy: ParkPolicy = .default,
        stateDirectory: FilePath? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
    ) {
        self.connection = connection
        self.client = client
        self.catalog = WindowCatalog(connection: connection)
        self.policy = policy
        self.journal = stateDirectory.map { directory in AtomicJournal(path: directory.appending("spaces-journal.json")) }
        self.now = now
    }

    deinit {
        do throws(DomainError<WindowServerReason>) {
            try shutdown()
        } catch {
            state.withLock { current in
                if case .live(var space)? = current.parkSpace.take() {
                    space.space_id = 0
                    _ = consume space
                }
            }
        }
    }

    // --- [PARKING]

    public func park(
        windowID: CGWindowID,
        originalFrame: CGRect,
        displayBounds: CGRect,
        currentSpaceID: UInt64? = nil,
    ) throws(DomainError<WindowServerReason>) -> (destination: ParkDestination, entry: ParkedWindowEntry) {
        let restoreSpaceID = currentSpaceID ?? (client == nil ? catalog.spaces(for: windowID).first : nil)
        return try state.withLock { current throws(DomainError<WindowServerReason>) in
            if let prior = current.entries[windowID] {
                return (Self.destination(of: prior), prior)
            }

            let entry =
                switch policy.strategy {
                    case .offscreenCorner: try offscreenEntry(windowID: windowID, frame: originalFrame, displayBounds: displayBounds, restoreSpaceID: restoreSpaceID)
                    case .unmanagedSpace(let level):
                        try parkUnmanaged(windowID: windowID, frame: originalFrame, restoreSpaceID: restoreSpaceID, level: level, state: &current)
                    case .automatic(let level):
                        try automaticEntry(windowID: windowID, frame: originalFrame, displayBounds: displayBounds, restoreSpaceID: restoreSpaceID, level: level, state: &current)
                }
            if entry.parkSpaceID == nil {
                try record(entry, in: &current)
            }
            return (Self.destination(of: entry), entry)
        }
    }

    public func unpark(windowID: CGWindowID, targetSpaceID: UInt64? = nil) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry? {
        try state.withLock { current throws(DomainError<WindowServerReason>) in
            guard let entry = current.entries[windowID] else { return nil }
            try restore(entry, targetSpaceID: targetSpaceID)
            let remaining = current.entries.filter { key, _ in key != windowID }
            try persist(remaining)
            current.entries = remaining
            try destroyOrphanedSpaces(restored: [entry], state: current)
            return entry
        }
    }

    public func parkedEntry(for windowID: CGWindowID) -> ParkedWindowEntry? {
        state.withLock { current in current.entries[windowID] }
    }

    public var parkedEntries: [ParkedWindowEntry] {
        state.withLock { current in Self.sortedEntries(current.entries) }
    }

    // --- [RECOVERY]

    public func recoverPendingJournal(targetSpaceID: UInt64? = nil) throws(DomainError<WindowServerReason>) -> [ParkedWindowEntry] {
        try state.withLock { current throws(DomainError<WindowServerReason>) in
            guard let journal else { return [] }
            let loaded: [ParkedWindowEntry] =
                switch Result(catching: { () throws(DomainError<FileReason>) in try journal.load() }) {
                    case .success(let entries): entries
                    case .failure(let error): throw DomainError<WindowServerReason>(subject: journal.path.string, reason: .foundation(error as NSError))
                }

            current.entries.merge(loaded.map { entry in (entry.windowID, entry) }) { existing, _ in existing }
            let restored = try restoreEntries(in: &current, targetSpaceID: targetSpaceID)
            try destroyOrphanedSpaces(restored: restored.entries, state: current)
            return restored.entries
        }
    }

    public func shutdown() throws(DomainError<WindowServerReason>) {
        try state.withLock { current throws(DomainError<WindowServerReason>) in
            let restored = try restoreEntries(in: &current)
            try destroyOrphanedSpaces(restored: restored.entries, state: current)
            guard restored.failures.isEmpty else {
                throw DomainError<WindowServerReason>(subject: "restore parked windows during shutdown", reason: .attempts(restored.failures))
            }
            if let client, let spaceID = current.parkSpace?.id {
                guard client.destroySpace(connection.sharedConnectionID, spaceID) else {
                    throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "SLSSpaceDestroy(\(spaceID))")
                }
            }
            current.parkSpace = nil
        }
    }

    private func restoreEntries(
        in current: inout RegistryState,
        targetSpaceID: UInt64? = nil,
    ) throws(DomainError<WindowServerReason>) -> (entries: [ParkedWindowEntry], failures: [DomainError<WindowServerReason>]) {
        guard !current.entries.isEmpty else { return ([], []) }
        let outcomes = Self.sortedEntries(current.entries).map { entry in
            (entry, Result { () throws(DomainError<WindowServerReason>) in try restore(entry, targetSpaceID: targetSpaceID) })
        }
        let recovered: [ParkedWindowEntry] = outcomes.compactMap { entry, result in
            switch result {
                case .success: entry
                case .failure: nil
            }
        }
        let recoveredIDs = Set(recovered.map(\.windowID))
        let remaining = current.entries.filter { key, _ in !recoveredIDs.contains(key) }
        let failures: [DomainError<WindowServerReason>] = outcomes.compactMap { _, result in
            switch result {
                case .success: nil
                case .failure(let error): error
            }
        }
        try persist(remaining)
        current.entries = remaining
        return (recovered, failures)
    }

    private func restore(_ entry: ParkedWindowEntry, targetSpaceID: UInt64?) throws(DomainError<WindowServerReason>) {
        switch (entry.parkSpaceID, entry.parkedFrame) {
            case (let parkSpaceID?, _):
                let windowIDs = [entry.windowID]
                let destination = targetSpaceID ?? entry.restoreSpaceID
                guard destination != parkSpaceID else {
                    throw DomainError<WindowServerReason>(subject: "restore window \(entry.windowID) to its parking space", reason: .refused)
                }
                let restored =
                    if let restoreSpaceID = destination {
                        transferWindows(windowIDs, to: restoreSpaceID)
                    } else {
                        client?.removeWindows(connection.sharedConnectionID, windowIDs, [parkSpaceID])
                            ?? rasm_sls_space_windows_remove(connection.sharedConnectionID, windowIDs.span, [parkSpaceID].span)
                    }
                guard restored else {
                    throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "restore window \(entry.windowID)")
                }
            case (nil, .some):
                if let client {
                    guard client.restoreFrame(entry.windowID, entry.originalFrame) else {
                        throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "restore frame for window \(entry.windowID)")
                    }
                } else {
                    guard let window = catalog.window(id: entry.windowID) else {
                        throw DomainError<WindowServerReason>(subject: "restore frame for window \(entry.windowID)", reason: .absent)
                    }
                    let framePolicy = FrameWritePolicy.default
                    _ = try FrameWriter.writeAttributesAndVerify(
                        entry.originalFrame,
                        to: entry.windowID,
                        pid: window.ownerPID,
                        accessor: .live(connectionID: connection.sharedConnectionID),
                        mode: framePolicy.mode,
                        verifyReadBack: true,
                        tolerance: framePolicy.readBackTolerance,
                    )
                }
            case (nil, nil):
                break
        }
    }

    // --- [MEMBERSHIP]

    private func automaticEntry(
        windowID: CGWindowID,
        frame: CGRect,
        displayBounds: CGRect,
        restoreSpaceID: UInt64?,
        level: Int32,
        state current: inout RegistryState,
    ) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry {
        do throws(DomainError<WindowServerReason>) {
            return try parkUnmanaged(windowID: windowID, frame: frame, restoreSpaceID: restoreSpaceID, level: level, state: &current)
        } catch  where current.entries[windowID] == nil && error.reason.is(\.windowServer) {
            return try offscreenEntry(windowID: windowID, frame: frame, displayBounds: displayBounds, restoreSpaceID: restoreSpaceID)
        }
    }

    private func parkUnmanaged(
        windowID: CGWindowID,
        frame: CGRect,
        restoreSpaceID: UInt64?,
        level: Int32,
        state current: inout RegistryState,
    ) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry {
        guard let restoreSpaceID, restoreSpaceID != 0 else {
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "resolve restore space for window \(windowID)")
        }
        let spaceID = try ensureParkSpace(level: level, state: &current)
        let entry = ParkedWindowEntry(
            windowID: windowID,
            parkSpaceID: spaceID,
            restoreSpaceID: restoreSpaceID,
            originalFrame: frame,
            parkedFrame: nil,
            parkedAt: now(),
        )
        try record(entry, in: &current)
        guard transferWindows([windowID], to: spaceID) else {
            let remaining = current.entries.filter { key, _ in key != windowID }
            try persist(remaining)
            current.entries = remaining
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "unmanaged space park window \(windowID)")
        }
        return entry
    }

    private func transferWindows(_ windowIDs: [CGWindowID], to spaceID: UInt64) -> Bool {
        client?.addAndRemoveWindows(connection.sharedConnectionID, windowIDs, spaceID, 0x7)
            ?? rasm_sls_space_windows_add_and_remove(connection.sharedConnectionID, spaceID, windowIDs.span, 0x7)
    }

    private func ensureParkSpace(level: Int32, state current: inout RegistryState) throws(DomainError<WindowServerReason>) -> UInt64 {
        if let id = current.parkSpace?.id { return id }
        guard client?.isSpacesAvailable() ?? rasm_sls_spaces_available_check() else {
            throw DomainError<WindowServerReason>(CGError.notImplemented, subject: "SLSSpaceCreate")
        }
        if let client {
            guard let id = client.createUnmanagedSpace(connection.sharedConnectionID, level), id != 0 else {
                throw DomainError<WindowServerReason>(CGError.notImplemented, subject: "SLSSpaceCreate")
            }
            current.parkSpace = .injected(id)
            return id
        }

        var rawSpace = SLSUnmanagedSpace()
        let status = unsafe CGError(rawValue: rasm_sls_unmanaged_space_create(connection.sharedConnectionID, 1, level, &rawSpace)) ?? .failure
        guard status == .success, rawSpace.space_id != 0 else {
            throw DomainError<WindowServerReason>(status, subject: "SLSSpaceCreate")
        }
        let id = rawSpace.space_id
        current.parkSpace = .live(consume rawSpace)
        return id
    }

    private func destroySpace(_ spaceID: UInt64) throws(DomainError<WindowServerReason>) {
        let destroyed =
            client?.destroySpace(connection.sharedConnectionID, spaceID)
            ?? (rasm_sls_space_destroy(connection.sharedConnectionID, spaceID) == CGError.success.rawValue)
        guard destroyed else {
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "SLSSpaceDestroy(\(spaceID))")
        }
    }

    private func destroyOrphanedSpaces(
        restored: [ParkedWindowEntry],
        state current: borrowing RegistryState,
    ) throws(DomainError<WindowServerReason>) {
        let activeParkSpaceID: UInt64? =
            switch current.parkSpace {
                case .some(let space): space.id
                case .none: nil
            }
        let retained = Set(current.entries.values.compactMap(\.parkSpaceID))
        let orphaned = Set(restored.compactMap(\.parkSpaceID)).subtracting(retained)
            .filter { $0 != activeParkSpaceID }
        for spaceID in orphaned {
            try destroySpace(spaceID)
        }
    }

    // --- [GEOMETRY]

    private func offscreenEntry(
        windowID: CGWindowID,
        frame: CGRect,
        displayBounds: CGRect,
        restoreSpaceID: UInt64?,
    ) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry {
        let displays: [CGRect]
        do {
            displays = try client?.displayBounds() ?? Display.active().map(\.bounds)
        } catch {
            throw DomainError<WindowServerReason>(subject: "display bounds for window \(windowID)", reason: .foundation(error as NSError))
        }

        let otherDisplays = displays.filter { $0 != displayBounds }
        let cornerFrame = CGRect(
            origin: CGPoint(x: displayBounds.maxX - policy.offscreenPeekSize, y: displayBounds.maxY - policy.offscreenPeekSize),
            size: frame.size,
        )
        let parkedFrame =
            if otherDisplays.contains(where: { bounds in bounds.intersects(cornerFrame) }) {
                HiddenWindowPlacementResolver.resolve(
                    offscreenEdge: .maxXEdge,
                    windowSize: frame.size,
                    displayFrame: displayBounds,
                    otherDisplayFrames: otherDisplays,
                    peekSize: policy.offscreenPeekSize,
                )
            } else {
                cornerFrame
            }
        return ParkedWindowEntry(
            windowID: windowID,
            parkSpaceID: nil,
            restoreSpaceID: restoreSpaceID,
            originalFrame: frame,
            parkedFrame: parkedFrame,
            parkedAt: now(),
        )
    }

    private static func destination(of entry: ParkedWindowEntry) -> ParkDestination {
        entry.parkSpaceID.map { .unmanagedSpace(spaceID: $0) }
            ?? .offscreenCorner((entry.parkedFrame ?? entry.originalFrame).origin)
    }

    // --- [JOURNAL]

    private static func sortedEntries(_ entries: [CGWindowID: ParkedWindowEntry]) -> [ParkedWindowEntry] {
        entries.values.sorted { first, second in first.windowID < second.windowID }
    }

    private func record(_ entry: ParkedWindowEntry, in current: inout RegistryState) throws(DomainError<WindowServerReason>) {
        let updated = current.entries.merging([entry.windowID: entry]) { _, new in new }
        try persist(updated)
        current.entries = updated
    }

    private func persist(_ entries: [CGWindowID: ParkedWindowEntry]) throws(DomainError<WindowServerReason>) {
        guard let journal else { return }
        do throws(DomainError<FileReason>) {
            try journal.save(Self.sortedEntries(entries))
        } catch {
            throw DomainError<WindowServerReason>(subject: journal.path.string, reason: .foundation(error as NSError))
        }
    }
}
