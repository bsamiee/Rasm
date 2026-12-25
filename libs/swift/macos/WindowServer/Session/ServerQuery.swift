internal import AppKit
public import CasePaths
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
public import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WINDOWS]

@MemberwiseInit(.public) public struct WindowTags: OptionSet, Hashable, Codable, Sendable {
    public static let document = Self(rawValue: 1 << 0)
    public static let floating = Self(rawValue: 1 << 1)
    public static let noDockBadge = Self(rawValue: 1 << 2)
    public static let disableShadow = Self(rawValue: 1 << 3)
    public static let attached = Self(rawValue: 1 << 7)
    public static let ignoreEvents = Self(rawValue: 1 << 9)
    public static let sticky = Self(rawValue: 1 << 11)
    public static let hideOnDeactivate = Self(rawValue: 1 << 14)
    public static let avoidsActivation = Self(rawValue: 1 << 15)
    public static let preventsActivation = Self(rawValue: 1 << 16)
    public static let ignoresCycle = Self(rawValue: 1 << 18)
    public static let ignoreAsFront = Self(rawValue: 1 << 21)
    public static let permittedBeforeLogin = Self(rawValue: 1 << 30)
    public static let modal = Self(rawValue: 1 << 31)
    public static let avoidsCapture = Self(rawValue: 1 << 38)
    public static let ignoreForExpose = Self(rawValue: 1 << 39)
    public static let hidden = Self(rawValue: 1 << 40)
    public static let includeInCycle = Self(rawValue: 1 << 41)
    public static let fullscreen = Self(rawValue: 1 << 43)
    public static let superSticky = Self(rawValue: 1 << 45)
    public static let attachesToMenuBar = Self(rawValue: 1 << 46)
    public static let mergesWithMenuBar = Self(rawValue: 1 << 47)
    public static let desktopPicture = Self(rawValue: 1 << 49)
    public static let neverFlattenDuringSwipes = Self(rawValue: 1 << 52)
    public static let fullscreenCapable = Self(rawValue: 1 << 53)
    public static let fullscreenTileCapable = Self(rawValue: 1 << 54)
    public static let minimized = Self(rawValue: 1 << 60)

    public let rawValue: UInt64
}

public struct WindowHit: Hashable, Sendable {
    public let id: CGWindowID
    public let ownerConnection: Int32
    public let localPoint: CGPoint
}

@MemberwiseInit(.public) public struct WindowRecord: Hashable, Sendable, Identifiable {
    @MemberwiseInit(.public) public struct Fields: OptionSet, Hashable, Sendable {
        public static let spaces = Self(rawValue: 1 << 0)
        public static let title = Self(rawValue: 1 << 1)
        public static let cornerRadii = Self(rawValue: 1 << 2)
        public static let onscreen = Self(rawValue: 1 << 3)
        public static let all: Self = [.spaces, .title, .cornerRadii]

        public let rawValue: UInt8
    }

    public let id: CGWindowID
    public let ownerPID: pid_t
    public let bounds: CGRect
    @Init(.public) public internal(set) var parentID: CGWindowID? = nil
    @Init(.public) public internal(set) var ownerConnection: Int32 = 0
    @Init(.public) public internal(set) var level: Int32 = 0
    @Init(.public) public internal(set) var title: String? = nil
    @Init(.public) public internal(set) var alpha: Float = 1
    @Init(.public) public internal(set) var isOrderedIn: Bool = false
    @Init(.public) public internal(set) var tags: WindowTags = []
    @Init(.public) public internal(set) var cornerRadii: BezelRadii? = nil
    @Init(.public) public internal(set) var spaceIDs: [SpaceRecord.ID]? = nil
    @Init(.ignore) var hasPrivateMetadata: Bool = true

    public var isMinimized: Bool? { hasPrivateMetadata ? tags.contains(.minimized) : nil }

    public var isHidden: Bool? { hasPrivateMetadata ? tags.contains(.hidden) : nil }

    public var isFullscreen: Bool? { hasPrivateMetadata ? tags.contains(.fullscreen) : nil }

    public var isSticky: Bool? { hasPrivateMetadata ? !tags.isDisjoint(with: [.sticky, .superSticky]) : nil }

    public var acceptsPointerInput: Bool { isOrderedIn && alpha > 0 && tags.isDisjoint(with: [.hidden, .minimized, .ignoreEvents]) }
}

extension WindowRecord {
    fileprivate init?(_ window: [String: Any], reading fields: Fields) {
        let id = window[kCGWindowNumber as String] as? CGWindowID
        let owner = window[kCGWindowOwnerPID as String] as? pid_t
        let bounds = (window[kCGWindowBounds as String] as? [String: Any]).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        let appearance = (window[kCGWindowLayer as String] as? Int32, window[kCGWindowAlpha as String] as? Float)
        switch (id, owner, bounds, appearance) {
        case (let id?, let owner?, let bounds?, (let level?, let alpha?)) where id != kCGNullWindowID && owner > 0:
            self.init(id: id, ownerPID: owner, bounds: bounds)
            hasPrivateMetadata = false
            self.level = level
            self.alpha = alpha
            title = fields.contains(.title) ? window[kCGWindowName as String] as? String : nil
            isOrderedIn = window[kCGWindowIsOnscreen as String] as? Bool == true
        default: return nil
        }
    }

    fileprivate init(_ window: SLSWindowIterator, id: CGWindowID, reading fields: Fields) {
        let radii: [Double] = ((fields.contains(.cornerRadii) ? unsafe SLSWindowIteratorGetResolvedCornerRadii?(window)?.takeRetainedValue() as? [NSNumber] : nil) ?? []).map(\.doubleValue)
        let parent: CGWindowID = SLSWindowIteratorGetParentID?(window) ?? kCGNullWindowID
        self.init(id: id, ownerPID: SLSWindowIteratorGetPID?(window) ?? 0, bounds: SLSWindowIteratorGetBounds?(window) ?? .null)
        hasPrivateMetadata = SLSWindowIteratorGetTags != nil && SLSWindowIteratorGetParentID != nil
        parentID = parent == kCGNullWindowID ? nil : parent
        ownerConnection = SLSWindowIteratorGetOwner?(window) ?? 0
        level = SLSWindowIteratorGetLevel?(window) ?? 0
        title = fields.contains(.title) ? unsafe SLSWindowIteratorCopyTitle?(window)?.takeRetainedValue() as String? : nil
        alpha = SLSWindowIteratorGetAlpha?(window) ?? 1
        isOrderedIn = (SLSWindowIteratorGetAttributes?(window) ?? 0) & (1 << 1) != 0
        tags = WindowTags(rawValue: SLSWindowIteratorGetTags?(window) ?? 0)
        cornerRadii = radii.count == 4 ? BezelRadii(topLeading: radii[0], topTrailing: radii[1], bottomLeading: radii[3], bottomTrailing: radii[2]) : nil
        spaceIDs = fields.contains(.spaces) ? SkyLightRegistry.spaces(unsafe SLSWindowIteratorCopySpaces?(window)?.takeRetainedValue())?.map(\.id) : nil
    }
}

@MemberwiseInit(.public) public struct WindowFilterPolicy: Codable, Equatable, Sendable {
    public static let standard = Self()

    public static let strict = Self(
        allowedLevels: CGWindowLevelForKey(.normalWindow)...CGWindowLevelForKey(.mainMenuWindow) - 1, excludedProcessNames: ["PIPAgent", "NotificationCenter", "notificationcenterui"],
        anyOfTags: [.document, .floating], excludeChildren: true)

    public var minSize: CGSize = CGSize(width: 48, height: 48)
    public var allowedLevels: ClosedRange<Int32> = 0...0
    public var excludedPIDs: Set<pid_t> = []
    public var excludedProcessNames: Set<String> = []
    public var excludedTags: WindowTags = [.minimized]
    public var anyOfTags: WindowTags = []
    public var excludeChildren: Bool = false
    public var minimumAlpha: Float = 0.01

    public func matches(_ record: WindowRecord, processName: String? = nil) -> Bool {
        allowedLevels.contains(record.level) && !excludedPIDs.contains(record.ownerPID) && processName.map(excludedProcessNames.contains) != true && record.alpha >= minimumAlpha
            && record.bounds.width >= minSize.width && record.bounds.height >= minSize.height && record.tags.isDisjoint(with: excludedTags)
            && (anyOfTags.isEmpty || (record.hasPrivateMetadata && !record.tags.isDisjoint(with: anyOfTags))) && (!excludeChildren || (record.hasPrivateMetadata && record.parentID == nil))
    }
}

// --- [SPACES]

@MemberwiseInit(.public) public struct SpaceAttributes: OptionSet, Hashable, Sendable {
    public static let orderedIn = Self(rawValue: 1 << 0)

    public let rawValue: UInt64
}

public enum NativeSpaceTarget: Hashable, Sendable {
    case space(Int)
    case previous
    case next
    case spaceID(SpaceRecord.ID)

    package var symbolicHotKeyID: UInt32? {
        switch self {
        case .previous: 79
        case .next: 81
        case .space(let index) where (1...16).contains(index): UInt32(117 + index)
        case .space, .spaceID: nil
        }
    }
}

public struct SpaceRecord: Hashable, Sendable, Identifiable {
    public let id: Tagged<Space, UInt64>
    package internal(set) var rawType: UInt32 = 0
    public internal(set) var attributes: SpaceAttributes = []

    public var isManaged: Bool { rawType == 0 }
    public var isFullscreen: Bool { rawType == 4 }
    public var isOrderedIn: Bool { attributes.contains(.orderedIn) }
}

@MemberwiseInit(.public) public struct ManagedDisplayRecord: Hashable, Sendable {
    @CasePathable @dynamicMemberLookup public enum Activation: Hashable, Sendable {
        case current(SpaceRecord.ID)
        case transitioning
        case unavailable
    }

    public let displayUUID: UUID
    public let spaces: IdentifiedArrayOf<SpaceRecord>
    public let activation: Activation

    init(displayUUID: UUID, spaces: IdentifiedArrayOf<SpaceRecord>, currentSpaceID: SpaceRecord.ID? = nil) {
        self.init(displayUUID: displayUUID, spaces: spaces, activation: currentSpaceID.flatMap { id in spaces[id: id] }.map { space in .current(space.id) } ?? .unavailable)
    }

    public var showsFullScreenSpace: Bool { activation.current.flatMap { id in spaces[id: id] }?.isFullscreen == true }

    public var managedSpaceIDs: [SpaceRecord.ID] { spaces.compactMap { space in space.isManaged && space.id != 0 ? space.id : nil } }

    func spaceID(for target: NativeSpaceTarget) -> SpaceRecord.ID? {
        switch target {
        case .space(let ordinal): ordinal > 0 ? managedSpaceIDs.dropFirst(ordinal - 1).first : nil
        case .spaceID(let id): id == 0 ? nil : spaces[id: id]?.id
        case .previous, .next:
            activation.current.flatMap { id in spaces.index(id: id) }.flatMap { current in
                let index = current + (target == .next ? 1 : -1)
                return spaces.indices.contains(index) && spaces[index].id != 0 ? spaces[index].id : nil
            }
        }
    }
}

public struct NativeSpaceSwitch: Codable, Equatable, Sendable {
    public let displayUUID: UUID
    public let fromSpaceID: SpaceRecord.ID
    public let spaceID: SpaceRecord.ID

    public var changed: Bool { fromSpaceID != spaceID }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {

    // --- [SYMBOLIC_HOTKEYS]

    public static var symbolicHotKeys: [UInt32: (keyCode: CGKeyCode, flags: CGEventFlags)] {
        let assigned = (0..<512 as Range<UInt32>).compactMap { id -> (UInt32, (keyCode: CGKeyCode, flags: CGEventFlags))? in
            var (character, keyCode, modifiers): (UInt16, CGKeyCode, UInt64) = (0, .max, 0)
            let status = unsafe CGSGetSymbolicHotKeyValue?(id, &character, &keyCode, &modifiers)
            return status == .success && keyCode != .max ? (id, (keyCode, CGEventFlags(rawValue: modifiers))) : nil
        }
        return Dictionary(uniqueKeysWithValues: assigned)
    }

    public static func isSymbolicHotKeyEnabled(_ id: UInt32) -> Bool? { CGSIsSymbolicHotKeyEnabled?(id) }

    public static func setSymbolicHotKey(_ id: UInt32, enabled: Bool) throws(WindowServerError) { try WindowServerError.check(CGSSetSymbolicHotKeyEnabled?(id, enabled) ?? .notImplemented) }

    // --- [WINDOWS]

    public static var stackedWindowIDs: [CGWindowID] { SkyLightRegistry.stackedWindowIDs() }

    package static var statusItemHosts: [pid_t: Set<CGWindowID>] {
        let level = CGWindowLevelForKey(.mainMenuWindow)
        let bars = (SkyLightRegistry.publicWindows([]) ?? []).filter { record in record.level == level && NSRunningApplication(processIdentifier: record.ownerPID) != nil }
        return Dictionary(grouping: bars, by: \.ownerPID).mapValues { owned in Set(owned.map(\.id)) }
    }

    public func windows(
        _ ids: [CGWindowID]? = nil, matching policy: WindowFilterPolicy? = nil, on spaceID: SpaceRecord.ID? = nil, reading fields: WindowRecord.Fields = .all
    ) throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> {
        let wanted = fields.union(spaceID == nil ? [] : .spaces)
        let records: [WindowRecord]? = ids?.isEmpty == true ? [] : withQueryConnection { queryID in transport.windows(queryID, ids ?? [], wanted) }
        let listed: IdentifiedArrayOf<WindowRecord> =
            switch records {
            case let records?: IdentifiedArray(records) { first, _ in first }
            case nil: throw .unanswered
            }
        let present = spaceID.map { space in listed.filter { record in record.spaceIDs?.contains(space) == true } } ?? listed
        return policy.map { policy -> IdentifiedArrayOf<WindowRecord> in
            let owners: Set<pid_t> = policy.excludedProcessNames.isEmpty ? [] : Set(present.map(\.ownerPID))
            let names = Dictionary(uniqueKeysWithValues: owners.compactMap { pid in processDisplayName(of: pid).map { name in (pid, name) } })
            return present.filter { record in policy.matches(record, processName: names[record.ownerPID]) }
        } ?? present
    }

    public func window(id: CGWindowID, reading fields: WindowRecord.Fields = .all) throws(WindowServerError) -> WindowRecord? {
        try windows(id == kCGNullWindowID ? [] : [id], reading: fields)[id: id]
    }

    public func window(at point: CGPoint) throws(WindowServerError) -> WindowRecord? {
        let struck =
            switch hit(at: point) {
            case let hit?: try window(id: hit.id)
            case nil: WindowRecord?.none
            }
        return switch struck {
        case let window?: window
        case nil: try windows(reading: [.onscreen]).first { record in record.bounds.contains(point) && record.acceptsPointerInput }
        }
    }

    @MainActor public func window(at point: CGPoint, below id: CGWindowID) throws(WindowServerError) -> WindowRecord? {
        let number = NSWindow.windowNumber(at: point.applying(.quartzToAppKit), belowWindowWithWindowNumber: Int(id))
        return try window(id: CGWindowID(exactly: number) ?? kCGNullWindowID)
    }

    public func hit(at point: CGPoint) -> WindowHit? { withQueryConnection { queryID in transport.windowAt(point, queryID) } }

    // --- [SPACES]

    @MainActor public var spaceLayout: SpaceLayout { transport.spaceLayout() }

    public func managedDisplays() -> [ManagedDisplayRecord] { withQueryConnection(transport.managedDisplays) }

    public func currentSpacesByDisplay() -> [UUID: SpaceRecord.ID] {
        Dictionary(managedDisplays().compactMap { display in display.activation.current.map { spaceID in (display.displayUUID, spaceID) } }) { first, _ in first }
    }

    public func spaceMembership(of windowID: CGWindowID) -> [SpaceRecord.ID]? { windowID == kCGNullWindowID ? nil : withQueryConnection { queryID in transport.windowSpaces(queryID, windowID, 0x7) } }

    @discardableResult public func switchSpace(
        to target: NativeSpaceTarget, settlingWithin timeout: Duration, on displayUUID: UUID? = nil, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> NativeSpaceSwitch {
        try WindowServerError.checkCancellation()
        let resolved = try await destination(of: target, on: displayUUID)
        try WindowServerError.checkCancellation()

        switch resolved.spaceID {
        case resolved.fromSpaceID: return resolved
        default:
            let serverChanges = Result { () throws(WindowServerError) in try notifications(for: [.activeSpaceChanged]) }
            let workspaceChanges = transport.spaceChanges()
            let submitted = transport.setCurrentSpace(sharedConnectionID, resolved.displayUUID, resolved.spaceID)
            try WindowServerError.check(submitted ? .success : .cannotComplete)
            let active: @Sendable () -> SpaceRecord.ID? = { [self] in managedDisplays().first { display in display.displayUUID == resolved.displayUUID }?.activation.current }
            switch active() {
            case resolved.spaceID: return resolved
            case _ where timeout > .zero:
                _ = await Task.withDeadline(in: timeout, clock: clock) {
                    await withTaskGroup(of: Bool.self) { group in
                        group.addTask { await workspaceChanges.contains { _ in active() == resolved.spaceID } }
                        switch serverChanges {
                        case .success(let stream):
                            group.addTask {
                                switch await Result(catching: { () async throws(any Error) in try await stream.contains { _ in active() == resolved.spaceID } }) {
                                case .success(let matched): matched
                                case .failure: false
                                }
                            }
                        case .failure: ()
                        }
                        _ = await group.first(where: \.self)
                        group.cancelAll()
                    }
                }
            default: ()
            }
            try WindowServerError.checkCancellation()
            return switch active() {
            case resolved.spaceID: resolved
            default: throw WindowServerError.unansweredMayHaveRun
            }
        }
    }

    private func destination(of target: NativeSpaceTarget, on displayUUID: UUID?) async throws(WindowServerError) -> NativeSpaceSwitch {
        let layout = await spaceLayout
        let displays = managedDisplays()
        let candidates: [ManagedDisplayRecord] =
            switch (layout, displayUUID, target) {
            case (.shared(let primary), _, _): primary.flatMap { uuid in displays.first { display in display.displayUUID == uuid } }.map { [$0] } ?? displays
            case (.separate, let uuid?, _): displays.filter { display in display.displayUUID == uuid }
            case (.separate, nil, .spaceID(let id)): displays.filter { display in display.spaces[id: id] != nil }
            case (.separate, nil, .space), (.separate, nil, .previous), (.separate, nil, .next): displays
            }
        let display = candidates.count == 1 ? candidates.first : nil
        return switch (display, display?.activation, display?.spaceID(for: target)) {
        case (let display?, .current(let current)?, let spaceID?): NativeSpaceSwitch(displayUUID: display.displayUUID, fromSpaceID: current, spaceID: spaceID)
        case (_, .current?, _): throw WindowServerError.refused
        case (_, .transitioning?, _): throw WindowServerError.refused
        case (_, .unavailable?, _): throw WindowServerError.unanswered
        case (_, nil, _): throw candidates.isEmpty ? WindowServerError.absent : WindowServerError.refused
        }
    }

    package func submitSpaceVisibility(_ visible: Bool, spaceIDs: [SpaceRecord.ID]) throws(WindowServerError) {
        try WindowServerError.check(spaceIDs.isEmpty || transport.setSpacesVisible(sharedConnectionID, spaceIDs, visible) ? .success : .cannotComplete)
    }
}

extension SkyLightRegistry {

    // --- [WINDOWS]

    static func windows(_ ids: [CGWindowID], reading fields: WindowRecord.Fields, on connectionID: Int32) -> [WindowRecord]? {
        let hasRequiredFields =
            SLSWindowIteratorAdvance != nil && SLSWindowIteratorGetWindowID != nil && SLSWindowIteratorGetPID != nil && SLSWindowIteratorGetBounds != nil && SLSWindowIteratorGetLevel != nil
            && SLSWindowIteratorGetAlpha != nil && (!fields.contains(.onscreen) || SLSWindowIteratorGetAttributes != nil)
        let query: ([CGWindowID]) -> [WindowRecord]? = { requested in
            let iterator: SLSWindowIterator? = unsafe (SLSWindowQueryWindows?(connectionID, requested as CFArray, fields.contains(.spaces) ? 1 << 2 : 0)?.takeRetainedValue()).flatMap { result in
                unsafe SLSWindowQueryResultCopyWindows?(result)?.takeRetainedValue()
            }
            return (hasRequiredFields ? iterator : nil).map { windows in
                sequence(state: windows) { iterator in SLSWindowIteratorAdvance?(iterator) == true ? iterator : nil }.compactMap { window in
                    (SLSWindowIteratorGetWindowID?(window)).flatMap { id -> WindowRecord? in
                        let record = WindowRecord(window, id: id, reading: fields)
                        return id != kCGNullWindowID && (!fields.contains(.onscreen) || record.isOrderedIn) ? record : nil
                    }
                }
            }
        }
        return query(ids).map { primary in
            let seen = Set(primary.map(\.id))
            let missing = ids.isEmpty ? stackedWindowIDs().filter { id in !seen.contains(id) } : []
            return missing.isEmpty ? primary : primary + (query(missing) ?? [])
        } ?? publicWindows(ids, reading: fields)
    }

    static func stackedWindowIDs() -> [CGWindowID] {
        cg_window_list_create(CGWindowListOption.optionOnScreenOnly.rawValue, kCGNullWindowID).map { list in
            (0..<CFArrayGetCount(list)).map { index in unsafe CGWindowID(truncatingIfNeeded: UInt(bitPattern: CFArrayGetValueAtIndex(list, index))) }
        } ?? []
    }

    static func publicWindows(_ ids: [CGWindowID], reading fields: WindowRecord.Fields = []) -> [WindowRecord]? {
        let listing: CGWindowListOption = fields.contains(.onscreen) ? .optionOnScreenOnly : .optionAll
        let descriptions: CFArray?
        switch ids.first {
        case nil: descriptions = CGWindowListCopyWindowInfo(listing, kCGNullWindowID)
        case .some:
            var rawWindowIDs = unsafe ids.map { unsafe UnsafeRawPointer(bitPattern: Int($0)) }
            descriptions = rawWindowIDs.withUnsafeMutableBufferPointer { buffer in
                let encoded: CFArray? = unsafe CFArrayCreate(nil, buffer.baseAddress, buffer.count, nil)
                return encoded.flatMap(CGWindowListCreateDescriptionFromArray)
            }
        }
        return (descriptions as? [[String: Any]]).map { rows in
            rows.compactMap { row in WindowRecord(row, reading: fields).flatMap { record in !fields.contains(.onscreen) || record.isOrderedIn ? record : nil } }
        }
    }

    static func window(at point: CGPoint, on connectionID: Int32) -> WindowHit? {
        unsafe hit { local, window, owner in unsafe SLSFindWindowByGeometry?(connectionID, 0, 1, 0, [point], local, window, owner) }
            ?? hit { local, window, owner in unsafe SLSFindWindowAndOwner?(connectionID, 0, 1, 0, [point], local, window, owner) }
    }

    @unsafe private static func hit(_ find: (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<Int32>) -> CGError?) -> WindowHit? {
        var (local, window, owner) = (CGPoint.zero, kCGNullWindowID, Int32.zero)
        return unsafe find(&local, &window, &owner) == .success && window != kCGNullWindowID ? WindowHit(id: window, ownerConnection: owner, localPoint: local) : nil
    }

    // --- [SPACES]

    static func managedDisplays(on connectionID: Int32) -> [ManagedDisplayRecord] {
        let displays: SLSManagedDisplayIterator? = unsafe (SLSWindowQueryWindows?(connectionID, [] as CFArray, (1 << 2) | (1 << 3))?.takeRetainedValue()).flatMap { result in
            unsafe SLSWindowQueryResultCopyManagedDisplays?(result)?.takeRetainedValue()
        }
        return displays.map { displays in
            let nativeDisplays = sequence(state: displays) { (iterator: inout SLSManagedDisplayIterator) -> SLSManagedDisplayIterator? in
                SLSManagedDisplayIteratorAdvance?(iterator) == true ? iterator : nil
            }
            return nativeDisplays.compactMap { display in
                (SLSManagedDisplayIteratorGetUUIDBytes?(display)).map { bytes in
                    let uuid = withUnsafeBytes(of: bytes) { raw in unsafe UUID(uuid: raw.loadUnaligned(as: uuid_t.self)) }
                    let identity = uuid.uuidString as CFString
                    let rows = IdentifiedArray(spaces(unsafe SLSManagedDisplayIteratorCopyManagedSpaces?(display)?.takeRetainedValue()) ?? []) { first, _ in first }
                    let activation: ManagedDisplayRecord.Activation =
                        switch SLSManagedDisplayIsAnimating?(connectionID, identity) {
                        case .some(true): .transitioning
                        case .some(false):
                            (SLSManagedDisplayGetCurrentSpace?(connectionID, identity)).map(SpaceRecord.ID.init(rawValue:)).flatMap { current in rows[id: current] }.map { space in .current(space.id) }
                                ?? .unavailable
                        case nil: .unavailable
                        }
                    return ManagedDisplayRecord(displayUUID: uuid, spaces: rows, activation: activation)
                }
            }
        } ?? []
    }

    fileprivate static func spaces(_ iterator: SLSSpaceIterator?) -> [SpaceRecord]? {
        (SLSSpaceIteratorAdvance == nil || SLSSpaceIteratorGetSpaceID == nil ? nil : iterator).map { spaces in
            sequence(state: spaces) { iterator in SLSSpaceIteratorAdvance?(iterator) == true ? iterator : nil }.compactMap { space in
                (SLSSpaceIteratorGetSpaceID?(space)).flatMap { id in
                    id == 0
                        ? nil : SpaceRecord(id: .init(rawValue: id), rawType: SLSSpaceIteratorGetType?(space) ?? 0, attributes: SpaceAttributes(rawValue: SLSSpaceIteratorGetAttributes?(space) ?? 0))
                }
            }
        }
    }
}
