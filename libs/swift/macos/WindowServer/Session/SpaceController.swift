@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Files
public import Foundation
internal import PrivateSPI.SkyLightProcesses
internal import PrivateSPI.WindowOverlay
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

public enum NativeSpaceTarget: Equatable, Hashable, Sendable {
    case space(Int)
    case previous
    case next

    public var symbolicHotKeyID: UInt32? {
        switch self {
            case .previous: 79
            case .next: 81
            case .space(let index) where (1...16).contains(index): UInt32(117 + index)
            case .space: nil
        }
    }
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

// --- [CONSTANTS] -----------------------------------------------------------------------

private let offscreenVisibleCornerPx: Double = 1
private let leftArrowKeyCode: CGKeyCode = 123
private let rightArrowKeyCode: CGKeyCode = 124

private let spaceNumberKeyCodes: [Int: CGKeyCode] = [
    1: 18, 2: 19, 3: 20, 4: 21, 5: 23,
    6: 22, 7: 26, 8: 28, 9: 25, 10: 29,
]

// --- [SERVICES] ------------------------------------------------------------------------

package struct SpaceOverlayClient: Sendable {
    package var isOverlayBridgeAvailable: @Sendable () -> Bool
    package var createUnmanagedSpace: @Sendable (Int32) -> SpaceID?
    package var destroyUnmanagedSpace: @Sendable (SpaceID) -> Bool
    package var moveWindows: @Sendable ([CGWindowID], SpaceID) -> Bool
    package var removeWindows: @Sendable ([CGWindowID], [SpaceID]) -> Bool
    package var addAndRemoveWindows: @Sendable ([CGWindowID], SpaceID, UInt32) -> Bool
    package var windowSpaces: @Sendable (CGWindowID, UInt32) -> [SpaceID]
    package var setWindowOrderRelative: @Sendable (AnyObject, WindowOrderPlacement, CGWindowID) -> Bool
    package var setWindowCaptureIgnored: @Sendable (Bool, CGWindowID, Int32) -> CGError
    package var isSymbolicHotKeyEnabled: @Sendable (UInt32) -> Bool
    package var setSymbolicHotKey: @Sendable (UInt32, Bool) -> CGError
    package var postSymbolicHotKey: @Sendable (NativeSpaceTarget) -> Bool

    package init(
        isOverlayBridgeAvailable: @escaping @Sendable () -> Bool = { false },
        createUnmanagedSpace: @escaping @Sendable (Int32) -> SpaceID? = { _ in nil },
        destroyUnmanagedSpace: @escaping @Sendable (SpaceID) -> Bool = { _ in false },
        moveWindows: @escaping @Sendable ([CGWindowID], SpaceID) -> Bool = { _, _ in false },
        removeWindows: @escaping @Sendable ([CGWindowID], [SpaceID]) -> Bool = { _, _ in false },
        addAndRemoveWindows: @escaping @Sendable ([CGWindowID], SpaceID, UInt32) -> Bool = { _, _, _ in false },
        windowSpaces: @escaping @Sendable (CGWindowID, UInt32) -> [SpaceID] = { _, _ in [] },
        setWindowOrderRelative: @escaping @Sendable (AnyObject, WindowOrderPlacement, CGWindowID) -> Bool = { _, _, _ in false },
        setWindowCaptureIgnored: @escaping @Sendable (Bool, CGWindowID, Int32) -> CGError = { _, _, _ in .failure },
        isSymbolicHotKeyEnabled: @escaping @Sendable (UInt32) -> Bool = { _ in false },
        setSymbolicHotKey: @escaping @Sendable (UInt32, Bool) -> CGError = { _, _ in .failure },
        postSymbolicHotKey: @escaping @Sendable (NativeSpaceTarget) -> Bool = { _ in false },
    ) {
        self.isOverlayBridgeAvailable = isOverlayBridgeAvailable
        self.createUnmanagedSpace = createUnmanagedSpace
        self.destroyUnmanagedSpace = destroyUnmanagedSpace
        self.moveWindows = moveWindows
        self.removeWindows = removeWindows
        self.addAndRemoveWindows = addAndRemoveWindows
        self.windowSpaces = windowSpaces
        self.setWindowOrderRelative = setWindowOrderRelative
        self.setWindowCaptureIgnored = setWindowCaptureIgnored
        self.isSymbolicHotKeyEnabled = isSymbolicHotKeyEnabled
        self.setSymbolicHotKey = setSymbolicHotKey
        self.postSymbolicHotKey = postSymbolicHotKey
    }

    package static let live = Self(
        isOverlayBridgeAvailable: {
            rasm_space_overlay_bridge_available_check()
        },
        createUnmanagedSpace: { level in
            let spaceID = rasm_space_overlay_space_create(1)
            guard spaceID != 0 else { return nil }
            guard rasm_space_overlay_space_level_set(spaceID, level) else {
                _ = rasm_space_overlay_space_destroy(spaceID)
                return nil
            }
            return spaceID
        },
        destroyUnmanagedSpace: { spaceID in
            rasm_space_overlay_space_destroy(spaceID)
        },
        moveWindows: { windowIDs, spaceID in
            guard !windowIDs.isEmpty else { return true }
            return rasm_space_overlay_windows_move(windowIDs.span, spaceID)
        },
        removeWindows: { windowIDs, spaceIDs in
            guard !windowIDs.isEmpty, !spaceIDs.isEmpty else { return true }
            return rasm_space_overlay_windows_remove(windowIDs.span, spaceIDs.span)
        },
        addAndRemoveWindows: { windowIDs, spaceID, options in
            guard !windowIDs.isEmpty else { return true }
            return rasm_space_overlay_windows_add_and_remove(spaceID, windowIDs.span, options)
        },
        windowSpaces: { windowID, options in
            let ids: [UInt32] = [windowID]
            guard let spaces = rasm_space_overlay_window_spaces_copy(ids.span, options) as? [NSNumber] else { return [] }
            return spaces.map(\.uint64Value)
        },
        setWindowOrderRelative: { window, placement, otherWindowID in
            guard rasm_wm_ordering_available_check() else { return false }
            return rasm_wm_window_order_relative(window as CFTypeRef, placement.rawValue, otherWindowID)
        },
        setWindowCaptureIgnored: { ignored, windowID, connectionID in
            CGError(rawValue: rasm_sls_window_capture_ignore_set(connectionID, windowID, ignored)) ?? .failure
        },
        isSymbolicHotKeyEnabled: { hotKeyID in
            rasm_sls_symbolic_hotkey_get(hotKeyID)
        },
        setSymbolicHotKey: { hotKeyID, enabled in
            CGError(rawValue: rasm_sls_symbolic_hotkey_set(hotKeyID, enabled)) ?? .failure
        },
        postSymbolicHotKey: { target in
            guard let hotKeyID = target.symbolicHotKeyID else { return false }
            let defaults = UserDefaults(suiteName: "com.apple.symbolichotkeys")
            let entry = (defaults?.dictionary(forKey: "AppleSymbolicHotKeys")?[String(hotKeyID)] as? [String: Any])
            let params = (entry?["value"] as? [String: Any])?["parameters"] as? [Int]
            let virtualKey: CGKeyCode? =
                if let keyCode = params.flatMap({ values in values.count >= 2 ? values[1] : nil }) {
                    CGKeyCode(keyCode)
                } else {
                    defaultVirtualKey(for: target)
                }
            let rawModifiers = params.flatMap { values in values.count >= 3 ? values[2] : nil }
            let flags: CGEventFlags =
                if let rawModifiers {
                    CGEventFlags(rawValue: UInt64(bitPattern: Int64(rawModifiers)))
                } else {
                    [.maskControl]
                }
            guard
                let virtualKey,
                let source = CGEventSource(stateID: .hidSystemState),
                let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
                let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false)
            else { return false }
            keyDown.flags = flags
            keyUp.flags = flags
            keyDown.post(tap: .cgSessionEventTap)
            keyUp.post(tap: .cgSessionEventTap)
            return true
        },
    )

    private static func defaultVirtualKey(for target: NativeSpaceTarget) -> CGKeyCode? {
        switch target {
            case .previous: leftArrowKeyCode
            case .next: rightArrowKeyCode
            case .space(let index): spaceNumberKeyCodes[index]
        }
    }
}

public final class SpaceController: Sendable {
    // --- [STATE]

    private struct ControllerState: Sendable {
        var parkSpaceID: SpaceID?
        var entries: [CGWindowID: ParkedWindowEntry] = [:]
    }

    private let connection: ServerConnection
    private let client: SpaceOverlayClient
    private let policy: ParkPolicy
    private let journalURL: URL?
    private let now: @Sendable () -> Date
    private let state = Mutex(ControllerState())

    // --- [INITIALIZATION]

    public convenience init(
        connection: ServerConnection,
        policy: ParkPolicy = .default,
        journalURL: URL? = nil,
    ) {
        self.init(
            connection: connection,
            client: .live,
            policy: policy,
            journalURL: journalURL,
            now: Date.init,
        )
    }

    public convenience init(
        connection: ServerConnection,
        policy: ParkPolicy = .default,
        journalPath: FilePath? = nil,
    ) {
        self.init(
            connection: connection,
            policy: policy,
            journalURL: journalPath?.url,
        )
    }

    package init(
        connection: ServerConnection,
        client: SpaceOverlayClient,
        policy: ParkPolicy = .default,
        journalURL: URL? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
    ) {
        self.connection = connection
        self.client = client
        self.policy = policy
        self.journalURL = journalURL
        self.now = now
    }

    deinit {
        let spaceID = state.withLock { current in current.parkSpaceID.take() }
        if let spaceID {
            _ = client.destroyUnmanagedSpace(spaceID)
        }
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
                return try parkOffscreen(windowID: windowID, originalFrame: originalFrame, displayBounds: displayBounds, restoreSpaceID: currentSpaceID)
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
                return try parkOffscreen(windowID: windowID, originalFrame: originalFrame, displayBounds: displayBounds, restoreSpaceID: currentSpaceID)
        }
    }

    public func unpark(windowID: CGWindowID, targetSpaceID: SpaceID? = nil) throws(WindowServerError) -> ParkedWindowEntry? {
        let removed = state.withLock { current in current.entries.removeValue(forKey: windowID) }
        guard let removed else { return nil }
        if let parkSpaceID = removed.parkSpaceID {
            if let restoreSpace = targetSpaceID ?? removed.restoreSpaceID {
                guard client.moveWindows([windowID], restoreSpace) else {
                    state.withLock { current in current.entries[windowID] = removed }
                    throw WindowServerError(CGError.cannotComplete, subject: "restore window \(windowID) to space \(restoreSpace)")
                }
            } else {
                _ = client.removeWindows([windowID], [parkSpaceID])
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
        for entry in loaded {
            if let parkSpaceID = entry.parkSpaceID {
                _ =
                    if let restoreSpace = targetSpaceID ?? entry.restoreSpaceID {
                        client.moveWindows([entry.windowID], restoreSpace)
                    } else {
                        client.removeWindows([entry.windowID], [parkSpaceID])
                    }
            }
        }
        let activeParkSpaceID = state.withLock { current in
            for entry in loaded {
                current.entries.removeValue(forKey: entry.windowID)
            }
            return current.parkSpaceID
        }
        for orphanedSpaceID in Set(loaded.compactMap(\.parkSpaceID)) where orphanedSpaceID != activeParkSpaceID {
            _ = client.destroyUnmanagedSpace(orphanedSpaceID)
        }
        try persistJournal()
        return loaded
    }

    // --- [SPACES]

    public func switchToNativeSpace(_ target: NativeSpaceTarget) throws(WindowServerError) {
        guard let hotKeyID = target.symbolicHotKeyID else {
            throw WindowServerError(subject: "native space \(target)", reason: .refused)
        }
        let wasEnabled = client.isSymbolicHotKeyEnabled(hotKeyID)
        if !wasEnabled {
            let status = client.setSymbolicHotKey(hotKeyID, true)
            guard status == .success else {
                throw WindowServerError(status, subject: "SLSSetSymbolicHotKeyEnabled(\(hotKeyID))")
            }
        }
        defer {
            if !wasEnabled {
                _ = client.setSymbolicHotKey(hotKeyID, false)
            }
        }
        guard client.postSymbolicHotKey(target) else {
            throw WindowServerError(CGError.cannotComplete, subject: "symbolic hotkey \(hotKeyID)")
        }
    }

    public func setWindowCaptureIgnored(_ ignored: Bool, windowID: CGWindowID) throws(WindowServerError) {
        let status = client.setWindowCaptureIgnored(ignored, windowID, connection.sharedConnectionID)
        guard status == .success else {
            throw WindowServerError(status, subject: "SLSSetWindowCaptureIgnore(\(windowID))")
        }
    }

    public func orderWindowRelative(_ window: AnyObject, placement: WindowOrderPlacement, relativeTo otherWindowID: CGWindowID) -> Bool {
        client.setWindowOrderRelative(window, placement, otherWindowID)
    }

    public func spaces(for windowID: CGWindowID, options: UInt32 = 0x7) -> [SpaceID] {
        client.windowSpaces(windowID, options)
    }

    // --- [PRIVATE_HELPERS]

    private func moveWindowToUnmanagedSpace(windowID: CGWindowID, level: Int32) throws(WindowServerError) -> SpaceID {
        let spaceID = try ensureParkSpace(level: level)
        guard client.moveWindows([windowID], spaceID) else {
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
        if let existing = state.withLock({ current in current.parkSpaceID }) {
            return existing
        }
        guard client.isOverlayBridgeAvailable(), let created = client.createUnmanagedSpace(level) else {
            throw WindowServerError(CGError.notImplemented, subject: "SLSSpaceCreate")
        }
        let winner = state.withLock { current -> SpaceID in
            if let raceWinner = current.parkSpaceID {
                return raceWinner
            }
            current.parkSpaceID = created
            return created
        }
        if winner != created {
            _ = client.destroyUnmanagedSpace(created)
        }
        return winner
    }

    private func parkOffscreen(
        windowID: CGWindowID,
        originalFrame: CGRect,
        displayBounds: CGRect,
        restoreSpaceID: SpaceID?,
    ) throws(WindowServerError) -> (destination: ParkDestination, entry: ParkedWindowEntry) {
        let cornerOrigin = CGPoint(
            x: displayBounds.maxX - offscreenVisibleCornerPx,
            y: displayBounds.maxY - offscreenVisibleCornerPx,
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
        guard let journalURL else { return [] }
        do {
            guard let data = try journalURL.ifPresent({ try Data(contentsOf: journalURL) }) else { return [] }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([ParkedWindowEntry].self, from: data)
        } catch {
            throw WindowServerError(subject: journalURL.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    private func persistJournal() throws(WindowServerError) {
        guard let journalURL else { return }
        let entries = parkedEntries
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(entries)
            try journalURL.writeAtomically(data)
        } catch {
            throw WindowServerError(subject: journalURL.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }
}
