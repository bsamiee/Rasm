@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Errors
public import Foundation
internal import PrivateSPI

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowTags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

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
}

public struct SpaceAttributes: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let orderedIn = Self(rawValue: 1 << 0)
}

public enum NativeSpaceTarget: Hashable, Sendable {
    case space(Int)
    case previous
    case next
    case spaceID(UInt64)

    public var symbolicHotKeyID: UInt32? {
        switch self {
        case .previous: 79
        case .next: 81
        case .space(let index) where (1...16).contains(index): UInt32(117 + index)
        case .space, .spaceID: nil
        }
    }
}

package enum SymbolicHotKeys {
    package static func isEnabled(_ hotKeyID: UInt32) -> Bool { rasm_sls_symbolic_hot_key_enabled(hotKeyID) }

    package static func setEnabled(_ hotKeyID: UInt32, enabled: Bool) throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(rasm_sls_symbolic_hot_key_enabled_set(hotKeyID, enabled), subject: "CGSSetSymbolicHotKeyEnabled(\(hotKeyID))")
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowRecord: Hashable, Sendable {
    // --- [TYPES]

    public struct Fields: OptionSet, Hashable, Sendable {
        public let rawValue: UInt64

        public init(rawValue: UInt64) { self.rawValue = rawValue }

        public static let spaces = Self(rawValue: 1 << 2)
        fileprivate static let managedDisplays = Self(rawValue: 1 << 3)
        public static let title = Self(rawValue: 1 << 32)
        public static let cornerRadii = Self(rawValue: 1 << 33)
        public static let all: Self = [.spaces, .title, .cornerRadii]

        fileprivate var query: UInt64 { intersection([.spaces, .managedDisplays]).rawValue }
    }

    // --- [PROPERTIES]

    public let id: CGWindowID
    public let ownerPID: pid_t
    public let bounds: CGRect
    public internal(set) var parentID: CGWindowID?
    public internal(set) var ownerConnection: Int32 = 0
    public internal(set) var level: Int32 = 0
    public internal(set) var title: String?
    public internal(set) var alpha: Float = 1
    public internal(set) var attributes: UInt32 = 0
    public internal(set) var tags: WindowTags = []
    public internal(set) var cornerRadii: BezelRadii?
    public internal(set) var spaceIDs: [UInt64] = []

    // --- [PROJECTIONS]

    public var isOrderedIn: Bool { attributes & (1 << 1) != 0 }

    public var resolvedCornerRadii: BezelRadii { cornerRadii ?? .uniform(BezelRadii.standardWindowCorner) }
}

public struct BezelRadii: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let topLeading: Double
    public let topTrailing: Double
    public let bottomLeading: Double
    public let bottomTrailing: Double

    // --- [CONSTANTS]

    public static let zero = uniform(0)
    public static let standardWindowCorner = 16.0

    // --- [INITIALIZATION]

    public init(topLeading: Double, topTrailing: Double, bottomLeading: Double, bottomTrailing: Double) {
        self.topLeading = topLeading
        self.topTrailing = topTrailing
        self.bottomLeading = bottomLeading
        self.bottomTrailing = bottomTrailing
    }

    public static func uniform(_ radius: Double) -> Self { Self(topLeading: radius, topTrailing: radius, bottomLeading: radius, bottomTrailing: radius) }
}

public struct SpaceRecord: Hashable, Sendable {
    // --- [PROPERTIES]

    public let id: UInt64
    public internal(set) var rawType: UInt32 = 0
    public internal(set) var attributes: SpaceAttributes = []

    // --- [PROJECTIONS]

    public var isManaged: Bool { rawType == 0 }
    public var isFullscreen: Bool { rawType == 4 }
    public var isOrderedIn: Bool { attributes.contains(.orderedIn) }
}

public struct ManagedDisplayRecord: Hashable, Sendable {
    // --- [PROPERTIES]

    public let displayUUID: UUID
    public let spaces: [SpaceRecord]

    // --- [PROJECTIONS]

    public var currentSpaceID: UInt64? { spaces.first(where: \.isOrderedIn)?.id ?? spaces.first?.id }

    func spaceID(for target: NativeSpaceTarget) -> UInt64? {
        let current = spaces.firstIndex { space in space.id == currentSpaceID }
        let index: Int? =
            switch target {
            case .space(let ordinal): ordinal - 1
            case .previous: current.map { current in current - 1 }
            case .next: current.map { current in current + 1 }
            case .spaceID(let id): spaces.firstIndex { space in space.id == id }
            }
        return index.flatMap { index in spaces.indices.contains(index) ? spaces[index].id : nil }
    }
}

public struct WindowFilterPolicy: Equatable, Sendable {
    // --- [PROPERTIES]

    public let minSize: CGSize
    public let allowedLevels: ClosedRange<Int32>
    public let excludedPIDs: Set<pid_t>
    public let excludedProcessNames: Set<String>
    public let excludedTags: WindowTags
    public let anyOfTags: WindowTags
    public let excludeChildren: Bool
    public let minimumAlpha: Float

    // --- [CONSTANTS]

    public static let standard = Self()

    public static let strict = Self(
        allowedLevels: CGWindowLevelForKey(.normalWindow)...CGWindowLevelForKey(.mainMenuWindow) - 1, excludedProcessNames: ["PIPAgent", "NotificationCenter", "notificationcenterui"],
        anyOfTags: [.document, .floating], excludeChildren: true)

    // --- [INITIALIZATION]

    public init(
        minSize: CGSize = CGSize(width: 48, height: 48), allowedLevels: ClosedRange<Int32> = 0...0, excludedPIDs: Set<pid_t> = [], excludedProcessNames: Set<String> = [],
        excludedTags: WindowTags = [.minimized], anyOfTags: WindowTags = [], excludeChildren: Bool = false, minimumAlpha: Float = 0.01
    ) {
        (self.minSize, self.allowedLevels, self.excludedPIDs, self.excludedProcessNames) = (minSize, allowedLevels, excludedPIDs, excludedProcessNames)
        (self.excludedTags, self.anyOfTags, self.excludeChildren, self.minimumAlpha) = (excludedTags, anyOfTags, excludeChildren, minimumAlpha)
    }

    // --- [PREDICATES]

    public func matches(_ record: WindowRecord, processName: String? = nil) -> Bool {
        allowedLevels.contains(record.level) && !excludedPIDs.contains(record.ownerPID) && processName.map(excludedProcessNames.contains) != true && record.alpha >= minimumAlpha
            && record.bounds.width >= minSize.width && record.bounds.height >= minSize.height && record.tags.isDisjoint(with: excludedTags)
            && (anyOfTags.isEmpty || !record.tags.isDisjoint(with: anyOfTags)) && (!excludeChildren || record.parentID == nil)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

extension ServerConnection {
    // --- [WINDOWS]

    public func windows(_ ids: [CGWindowID] = [], reading fields: WindowRecord.Fields = .all) -> [WindowRecord] { withQueryConnection { queryID in transport.windows(queryID, ids, fields) } }

    public func window(id: CGWindowID, reading fields: WindowRecord.Fields = .all) -> WindowRecord? { windows([id], reading: fields).first { record in record.id == id } }

    public func windows(matching policy: WindowFilterPolicy, on spaceID: UInt64? = nil) -> [WindowRecord] {
        let records = windows().filter { record in spaceID.map(record.spaceIDs.contains) ?? true }
        let owners: Set<pid_t> = policy.excludedProcessNames.isEmpty ? [] : Set(records.map(\.ownerPID))
        let names = Dictionary(uniqueKeysWithValues: owners.compactMap { pid in processDisplayName(of: pid).map { name in (pid, name) } })
        return records.filter { record in policy.matches(record, processName: names[record.ownerPID]) }
    }

    public func window(at point: CGPoint, excluding excludedID: CGWindowID? = nil) -> WindowRecord? {
        let hit = withQueryConnection { queryID in transport.windowAt(point, queryID) }
        return hit.flatMap { id in id == excludedID ? nil : window(id: id) } ?? windows().first { record in record.id != excludedID && record.bounds.contains(point) }
    }

    // --- [SPACES]

    public func managedDisplays() -> [ManagedDisplayRecord] { withQueryConnection(transport.managedDisplays) }

    public func currentSpacesByDisplay() -> [UUID: UInt64] {
        Dictionary(managedDisplays().compactMap { display in display.currentSpaceID.map { spaceID in (display.displayUUID, spaceID) } }, uniquingKeysWith: { first, _ in first })
    }

    public func spaceIDs(for windowID: CGWindowID) -> [UInt64] { withQueryConnection { queryID in transport.windowSpaces(queryID, windowID) } }

    public func switchSpace(to target: NativeSpaceTarget, on displayUUID: UUID? = nil) throws(DomainError<WindowServerReason>) {
        let displays = managedDisplays()
        let display: ManagedDisplayRecord? =
            switch (displayUUID, target) {
            case (let uuid?, _): displays.first { display in display.displayUUID == uuid }
            case (nil, .spaceID(let id)): displays.first { display in display.spaces.contains { space in space.id == id } }
            case (nil, .space), (nil, .previous), (nil, .next): displays.first { display in !display.spaces.isEmpty }
            }
        let (uuid, spaceID): (UUID, UInt64) =
            switch (display, display?.spaceID(for: target)) {
            case let (display?, spaceID?): (display.displayUUID, spaceID)
            case (_?, nil): throw DomainError<WindowServerReason>(subject: "native space \(target)", reason: .refused)
            case (nil, _): throw DomainError<WindowServerReason>(subject: "managed display", reason: .absent)
            }
        try DomainError<WindowServerReason>.check(transport.setCurrentSpace(sharedConnectionID, uuid, spaceID) ? .success : .cannotComplete, subject: "SLSManagedDisplaySetCurrentSpace(\(spaceID))")
    }

    public func setSpacesVisible(_ visible: Bool, spaceIDs: [UInt64]) throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(transport.setSpacesVisible(sharedConnectionID, spaceIDs, visible) ? .success : .cannotComplete, subject: visible ? "SLSShowSpaces" : "SLSHideSpaces")
    }
}

extension SkyLightRegistry {
    // --- [WINDOWS]

    static func windows(_ ids: [CGWindowID], reading fields: WindowRecord.Fields, on connectionID: Int32) -> [WindowRecord] {
        let windows: SLSWindowIterator? = unsafe (SLSWindowQueryWindows?(connectionID, ids as CFArray, fields.query)?.takeRetainedValue()).flatMap { result in
            unsafe SLSWindowQueryResultCopyWindows?(result)?.takeRetainedValue()
        }
        return windows.map { windows in
            sequence(state: windows) { iterator in SLSWindowIteratorAdvance?(iterator) == true ? iterator : nil }.compactMap { window in
                (SLSWindowIteratorGetWindowID?(window)).flatMap { id in id == kCGNullWindowID ? nil : WindowRecord(window, id: id, reading: fields) }
            }
        } ?? []
    }

    static func window(at point: CGPoint, on connectionID: Int32) -> CGWindowID? {
        unsafe hit { local, window, owner in unsafe SLSFindWindowByGeometry?(connectionID, 0, 1, 0, [point], local, window, owner) }
            ?? hit { local, window, owner in unsafe SLSFindWindowAndOwner?(connectionID, 0, 1, 0, [point], local, window, owner) }
    }

    @unsafe private static func hit(_ find: (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<Int32>) -> CGError?) -> CGWindowID? {
        var (local, window, owner) = (CGPoint.zero, kCGNullWindowID, Int32.zero)
        return unsafe find(&local, &window, &owner) == .success && window != kCGNullWindowID ? window : nil
    }

    // --- [SPACES]

    static func managedDisplays(on connectionID: Int32) -> [ManagedDisplayRecord] {
        let fields: WindowRecord.Fields = [.spaces, .managedDisplays]
        let displays: SLSManagedDisplayIterator? = unsafe (SLSWindowQueryWindows?(connectionID, [] as CFArray, fields.query)?.takeRetainedValue()).flatMap { result in
            unsafe SLSWindowQueryResultCopyManagedDisplays?(result)?.takeRetainedValue()
        }
        return displays.map { displays in
            sequence(state: displays) { iterator in SLSManagedDisplayIteratorAdvance?(iterator) == true ? iterator : nil }.compactMap { display in
                (SLSManagedDisplayIteratorGetUUIDBytes?(display)).map { bytes in
                    ManagedDisplayRecord(
                        displayUUID: withUnsafeBytes(of: bytes) { raw in unsafe UUID(uuid: raw.loadUnaligned(as: uuid_t.self)) },
                        spaces: spaces(unsafe SLSManagedDisplayIteratorCopyManagedSpaces?(display)?.takeRetainedValue()))
                }
            }
        } ?? []
    }

    fileprivate static func spaces(_ iterator: SLSSpaceIterator?) -> [SpaceRecord] {
        iterator.map { spaces in
            sequence(state: spaces) { iterator in SLSSpaceIteratorAdvance?(iterator) == true ? iterator : nil }.compactMap { space in
                (SLSSpaceIteratorGetSpaceID?(space)).flatMap { id in
                    id == 0 ? nil : SpaceRecord(id: id, rawType: SLSSpaceIteratorGetType?(space) ?? 0, attributes: SpaceAttributes(rawValue: SLSSpaceIteratorGetAttributes?(space) ?? 0))
                }
            }
        } ?? []
    }
}

extension WindowRecord {
    fileprivate init(_ window: SLSWindowIterator, id: CGWindowID, reading fields: Fields) {
        let radii: [Double] = ((fields.contains(.cornerRadii) ? unsafe SLSWindowIteratorGetResolvedCornerRadii?(window)?.takeRetainedValue() as? [NSNumber] : nil) ?? []).map(\.doubleValue)
        let parent: CGWindowID = SLSWindowIteratorGetParentID?(window) ?? kCGNullWindowID
        self.init(id: id, ownerPID: SLSWindowIteratorGetPID?(window) ?? 0, bounds: SLSWindowIteratorGetBounds?(window) ?? .null)
        parentID = parent == kCGNullWindowID ? nil : parent
        ownerConnection = SLSWindowIteratorGetOwner?(window) ?? 0
        level = SLSWindowIteratorGetLevel?(window) ?? 0
        title = fields.contains(.title) ? unsafe SLSWindowIteratorCopyTitle?(window)?.takeRetainedValue() as String? : nil
        alpha = SLSWindowIteratorGetAlpha?(window) ?? 1
        attributes = SLSWindowIteratorGetAttributes?(window) ?? 0
        tags = WindowTags(rawValue: SLSWindowIteratorGetTags?(window) ?? 0)
        cornerRadii = radii.count == 4 ? BezelRadii(topLeading: radii[0], topTrailing: radii[1], bottomLeading: radii[3], bottomTrailing: radii[2]) : nil
        spaceIDs = fields.contains(.spaces) ? SkyLightRegistry.spaces(unsafe SLSWindowIteratorCopySpaces?(window)?.takeRetainedValue()).map(\.id) : []
    }
}
