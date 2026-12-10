public import CoreGraphics
internal import Files
public import Foundation
internal import PrivateSPI.SkyLightSpaces
internal import Synchronization
public import System
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ParkPolicy: Equatable, Sendable {
    case automatic(level: Int32 = 400)
    case unmanagedSpace(level: Int32 = 400)
    case offscreenCorner

    public static var `default`: Self { .automatic(level: 400) }
}

public enum ParkDestination: Equatable, Sendable {
    case unmanagedSpace(spaceID: SpaceID)
    case offscreenCorner(CGPoint)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ParkedWindowEntry: Codable, Equatable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let windowID: CGWindowID
    public let parkSpaceID: SpaceID?
    public let restoreSpaceID: SpaceID?
    public let originalFrame: CGRect
    public let parkedFrame: CGRect?
    public let parkedAt: Date

    // --- [INITIALIZATION]

    public init(
        windowID: CGWindowID,
        parkSpaceID: SpaceID?,
        restoreSpaceID: SpaceID?,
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
    package var createUnmanagedSpace: @Sendable (Int32, Int32) -> SpaceID?
    package var destroySpace: @Sendable (Int32, SpaceID) -> Bool
    package var moveWindows: @Sendable (Int32, [CGWindowID], SpaceID) -> Bool
    package var removeWindows: @Sendable (Int32, [CGWindowID], [SpaceID]) -> Bool
    package var addAndRemoveWindows: @Sendable (Int32, [CGWindowID], SpaceID, UInt32) -> Bool

    package init(
        isSpacesAvailable: @escaping @Sendable () -> Bool = { false },
        createUnmanagedSpace: @escaping @Sendable (Int32, Int32) -> SpaceID? = { _, _ in nil },
        destroySpace: @escaping @Sendable (Int32, SpaceID) -> Bool = { _, _ in false },
        moveWindows: @escaping @Sendable (Int32, [CGWindowID], SpaceID) -> Bool = { _, _, _ in false },
        removeWindows: @escaping @Sendable (Int32, [CGWindowID], [SpaceID]) -> Bool = { _, _, _ in false },
        addAndRemoveWindows: @escaping @Sendable (Int32, [CGWindowID], SpaceID, UInt32) -> Bool = { _, _, _, _ in false },
    ) {
        self.isSpacesAvailable = isSpacesAvailable
        self.createUnmanagedSpace = createUnmanagedSpace
        self.destroySpace = destroySpace
        self.moveWindows = moveWindows
        self.removeWindows = removeWindows
        self.addAndRemoveWindows = addAndRemoveWindows
    }

    package static let live = Self(
        isSpacesAvailable: {
            rasm_sls_spaces_available_check()
        },
        createUnmanagedSpace: { _, _ in nil },
        destroySpace: { connectionID, spaceID in
            rasm_sls_space_destroy(connectionID, spaceID) == CGError.success.rawValue
        },
        moveWindows: { connectionID, windowIDs, spaceID in
            guard !windowIDs.isEmpty else { return true }
            return rasm_sls_space_windows_move(connectionID, windowIDs.span, spaceID)
        },
        removeWindows: { connectionID, windowIDs, spaceIDs in
            guard !windowIDs.isEmpty, !spaceIDs.isEmpty else { return true }
            return rasm_sls_space_windows_remove(connectionID, windowIDs.span, spaceIDs.span)
        },
        addAndRemoveWindows: { connectionID, windowIDs, spaceID, options in
            guard !windowIDs.isEmpty else { return true }
            return rasm_sls_space_windows_add_and_remove(connectionID, spaceID, windowIDs.span, options)
        },
    )
}

private struct InjectedUnmanagedSpace: ~Copyable {
    let id: SpaceID
    let connectionID: Int32
    let destroy: @Sendable (Int32, SpaceID) -> Bool

    deinit {
        _ = destroy(connectionID, id)
    }
}

private enum OwnedUnmanagedSpace: ~Copyable {
    case live(SLSUnmanagedSpace)
    case injected(InjectedUnmanagedSpace)

    var id: SpaceID {
        switch self {
            case .live(let space): space.space_id
            case .injected(let space): space.id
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
    private let client: UnmanagedSpaceClient
    private let useLiveSpaceHandle: Bool
    private let policy: ParkPolicy
    private let journal: AtomicJournal<ParkedWindowEntry>?
    private let now: @Sendable () -> Date
    private let state = Mutex(RegistryState())

    // --- [INITIALIZATION]

    public init(
        connection: ServerConnection,
        policy: ParkPolicy = .default,
        journalPath: FilePath? = nil,
    ) {
        self.connection = connection
        self.client = .live
        self.useLiveSpaceHandle = true
        self.policy = policy
        self.journal = journalPath.map { path in AtomicJournal<ParkedWindowEntry>(path: path) }
        self.now = Date.init
    }

    package init(
        connection: ServerConnection,
        client: UnmanagedSpaceClient,
        policy: ParkPolicy = .default,
        journalPath: FilePath? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
    ) {
        self.connection = connection
        self.client = client
        self.useLiveSpaceHandle = false
        self.policy = policy
        self.journal = journalPath.map { path in AtomicJournal<ParkedWindowEntry>(path: path) }
        self.now = now
    }

    // --- [PARKING]

    public func park(
        windowID: CGWindowID,
        originalFrame: CGRect,
        displayBounds: CGRect,
        currentSpaceID: SpaceID? = nil,
    ) throws(WindowServerError) -> (destination: ParkDestination, entry: ParkedWindowEntry) {
        switch policy {
            case .offscreenCorner:
                return try parkOffscreen(
                    windowID: windowID,
                    originalFrame: originalFrame,
                    displayBounds: displayBounds,
                    restoreSpaceID: currentSpaceID,
                )
            case .unmanagedSpace(let level):
                let spaceID = try moveWindowToUnmanagedSpace(windowID: windowID, level: level)
                return try recordUnmanagedPark(
                    windowID: windowID,
                    spaceID: spaceID,
                    restoreSpaceID: currentSpaceID,
                    originalFrame: originalFrame,
                )
            case .automatic(let level):
                if let spaceID = try? moveWindowToUnmanagedSpace(windowID: windowID, level: level) {
                    return try recordUnmanagedPark(
                        windowID: windowID,
                        spaceID: spaceID,
                        restoreSpaceID: currentSpaceID,
                        originalFrame: originalFrame,
                    )
                }
                return try parkOffscreen(
                    windowID: windowID,
                    originalFrame: originalFrame,
                    displayBounds: displayBounds,
                    restoreSpaceID: currentSpaceID,
                )
        }
    }

    public func unpark(windowID: CGWindowID, targetSpaceID: SpaceID? = nil) throws(WindowServerError) -> ParkedWindowEntry? {
        let removed = state.withLock { current in current.entries.removeValue(forKey: windowID) }
        guard let removed else { return nil }
        if let parkSpaceID = removed.parkSpaceID {
            let restored =
                if let restoreSpace = targetSpaceID ?? removed.restoreSpaceID {
                    client.moveWindows(connection.sharedConnectionID, [windowID], restoreSpace)
                } else {
                    client.removeWindows(connection.sharedConnectionID, [windowID], [parkSpaceID])
                }
            guard restored else {
                state.withLock { current in current.entries[windowID] = removed }
                throw WindowServerError(CGError.cannotComplete, subject: "restore window \(windowID)")
            }
        }
        try persistJournal()
        return removed
    }

    public func parkedEntry(for windowID: CGWindowID) -> ParkedWindowEntry? {
        state.withLock { current in current.entries[windowID] }
    }

    public var parkedEntries: [ParkedWindowEntry] {
        state.withLock { current in Array(current.entries.values) }.sorted(using: KeyPathComparator(\.windowID))
    }

    // --- [RECOVERY]

    public func recoverPendingJournal(targetSpaceID: SpaceID? = nil) throws(WindowServerError) -> [ParkedWindowEntry] {
        let loaded = try loadJournal()
        guard !loaded.isEmpty else { return [] }
        let connectionID = connection.sharedConnectionID
        let outcomes: [(entry: ParkedWindowEntry, restored: Bool)] = loaded.map { entry in
            guard let parkSpaceID = entry.parkSpaceID else { return (entry, true) }
            let restored =
                if let restoreSpace = targetSpaceID ?? entry.restoreSpaceID {
                    client.moveWindows(connectionID, [entry.windowID], restoreSpace)
                } else {
                    client.removeWindows(connectionID, [entry.windowID], [parkSpaceID])
                }
            return (entry, restored)
        }
        let recovered = outcomes.filter(\.restored).map(\.entry)
        let failed = outcomes.filter { outcome in !outcome.restored }.map(\.entry)
        let activeParkSpaceID: SpaceID? = state.withLock { current in
            for entry in recovered {
                current.entries.removeValue(forKey: entry.windowID)
            }
            for entry in failed {
                current.entries[entry.windowID] = entry
            }
            return current.parkSpace?.id
        }
        let retainedSpaceIDs = Set(failed.compactMap(\.parkSpaceID))
        let orphanedSpaceIDs = Set(recovered.compactMap(\.parkSpaceID))
            .subtracting(retainedSpaceIDs)
            .filter { spaceID in spaceID != activeParkSpaceID }
        for orphanedSpaceID in orphanedSpaceIDs {
            _ = client.destroySpace(connectionID, orphanedSpaceID)
        }
        try persistJournal()
        return recovered
    }

    // --- [PRIVATE_HELPERS]

    private func moveWindowToUnmanagedSpace(windowID: CGWindowID, level: Int32) throws(WindowServerError) -> SpaceID {
        let spaceID = try ensureParkSpace(level: level)
        guard client.moveWindows(connection.sharedConnectionID, [windowID], spaceID) else {
            throw WindowServerError(CGError.cannotComplete, subject: "unmanaged space park window \(windowID)")
        }
        return spaceID
    }

    private func recordUnmanagedPark(
        windowID: CGWindowID,
        spaceID: SpaceID,
        restoreSpaceID: SpaceID?,
        originalFrame: CGRect,
    ) throws(WindowServerError) -> (destination: ParkDestination, entry: ParkedWindowEntry) {
        let entry = ParkedWindowEntry(
            windowID: windowID,
            parkSpaceID: spaceID,
            restoreSpaceID: restoreSpaceID,
            originalFrame: originalFrame,
            parkedFrame: nil,
            parkedAt: now(),
        )
        try recordParkedEntry(entry)
        return (.unmanagedSpace(spaceID: spaceID), entry)
    }

    private func ensureParkSpace(level: Int32) throws(WindowServerError) -> SpaceID {
        if let existing = state.withLock({ current in current.parkSpace?.id }) {
            return existing
        }
        guard client.isSpacesAvailable() else {
            throw WindowServerError(CGError.notImplemented, subject: "SLSSpaceCreate")
        }
        var created: OwnedUnmanagedSpace? = try allocateParkSpace(level: level)
        let createdID = created?.id ?? 0
        let winnerID: SpaceID = state.withLock { current in
            if let existingID = current.parkSpace?.id {
                return existingID
            }
            current.parkSpace = created.take()
            return createdID
        }
        _ = created.take()
        return winnerID
    }

    private func allocateParkSpace(level: Int32) throws(WindowServerError) -> OwnedUnmanagedSpace {
        let connectionID = connection.sharedConnectionID
        if useLiveSpaceHandle {
            var rawSpace = SLSUnmanagedSpace()
            let status = unsafe CGError(rawValue: rasm_sls_unmanaged_space_create(connectionID, 1, level, &rawSpace)) ?? .failure
            guard status == .success, rawSpace.space_id != 0 else {
                throw WindowServerError(status, subject: "SLSSpaceCreate")
            }
            return .live(consume rawSpace)
        }
        guard let spaceID = client.createUnmanagedSpace(connectionID, level) else {
            throw WindowServerError(CGError.notImplemented, subject: "SLSSpaceCreate")
        }
        return .injected(InjectedUnmanagedSpace(id: spaceID, connectionID: connectionID, destroy: client.destroySpace))
    }

    private static let offscreenVisibleCornerPx: Double = 1

    private func parkOffscreen(
        windowID: CGWindowID,
        originalFrame: CGRect,
        displayBounds: CGRect,
        restoreSpaceID: SpaceID?,
    ) throws(WindowServerError) -> (destination: ParkDestination, entry: ParkedWindowEntry) {
        let cornerOrigin = CGPoint(
            x: displayBounds.maxX - Self.offscreenVisibleCornerPx,
            y: displayBounds.maxY - Self.offscreenVisibleCornerPx,
        )
        let entry = ParkedWindowEntry(
            windowID: windowID,
            parkSpaceID: nil,
            restoreSpaceID: restoreSpaceID,
            originalFrame: originalFrame,
            parkedFrame: CGRect(origin: cornerOrigin, size: originalFrame.size),
            parkedAt: now(),
        )
        try recordParkedEntry(entry)
        return (.offscreenCorner(cornerOrigin), entry)
    }

    private func recordParkedEntry(_ entry: ParkedWindowEntry) throws(WindowServerError) {
        let previous = state.withLock { current -> ParkedWindowEntry? in
            let prior = current.entries[entry.windowID]
            current.entries[entry.windowID] = entry
            return prior
        }
        do throws(WindowServerError) {
            try persistJournal()
        } catch {
            state.withLock { current in
                current.entries[entry.windowID] = previous
            }
            throw error
        }
    }

    private func loadJournal() throws(WindowServerError) -> [ParkedWindowEntry] {
        guard let journal else { return [] }
        do throws(FileError) {
            return try journal.load()
        } catch {
            throw WindowServerError(subject: journal.path.string, reason: .foundation(error as NSError))
        }
    }

    private func persistJournal() throws(WindowServerError) {
        guard let journal else { return }
        do throws(FileError) {
            try journal.save(parkedEntries)
        } catch {
            throw WindowServerError(subject: journal.path.string, reason: .foundation(error as NSError))
        }
    }
}
