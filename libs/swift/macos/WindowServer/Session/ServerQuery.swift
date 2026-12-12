@unsafe @preconcurrency internal import CoreFoundation
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
package import Encoding
public import Foundation
internal import PrivateSPI
package import Desktop

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowTags: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws { self.init(rawValue: try decoder.singleValueContainer().decode(UInt64.self)) }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(rawValue)
    }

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
    package static func isEnabled(_ hotKeyID: UInt32) -> Bool? { CGSIsSymbolicHotKeyEnabled?(hotKeyID) }

    package static func setEnabled(_ hotKeyID: UInt32, enabled: Bool) throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(CGSSetSymbolicHotKeyEnabled?(hotKeyID, enabled) ?? .notImplemented, subject: "CGSSetSymbolicHotKeyEnabled(\(hotKeyID))")
    }
}

// --- [MODELS] --------------------------------------------------------------------------

package struct WindowHit: Hashable, Sendable {
    package let id: CGWindowID
    package let ownerConnection: Int32
    package let localPoint: CGPoint
}

package struct WindowRecord: Hashable, Sendable {
    // --- [TYPES]

    package struct Fields: OptionSet, Hashable, Sendable {
        package let rawValue: UInt64

        package init(rawValue: UInt64) { self.rawValue = rawValue }

        package static let spaces = Self(rawValue: 1 << 2)
        fileprivate static let managedDisplays = Self(rawValue: 1 << 3)
        package static let title = Self(rawValue: 1 << 32)
        package static let cornerRadii = Self(rawValue: 1 << 33)
        package static let onscreen = Self(rawValue: 1 << 34)
        package static let all: Self = [.spaces, .title, .cornerRadii]

        fileprivate var query: UInt64 { subtracting([.title, .cornerRadii, .onscreen]).rawValue }
    }

    // --- [PROPERTIES]

    package let id: CGWindowID
    package let ownerPID: pid_t
    package let bounds: CGRect
    package internal(set) var parentID: CGWindowID?
    package internal(set) var ownerConnection: Int32 = 0
    package internal(set) var level: Int32 = 0
    package internal(set) var title: String?
    package internal(set) var alpha: Float = 1
    package internal(set) var attributes: UInt32 = 0
    package internal(set) var tags: WindowTags = []
    package internal(set) var cornerRadii: BezelRadii?
    package internal(set) var spaceIDs: [UInt64] = []
    package internal(set) var hasPrivateMetadata = true

    // --- [PROJECTIONS]

    package var isOrderedIn: Bool { attributes & (1 << 1) != 0 }

    package var acceptsPointerInput: Bool { isOrderedIn && alpha > 0 && tags.isDisjoint(with: [.hidden, .minimized, .ignoreEvents]) }

    package var resolvedCornerRadii: BezelRadii { cornerRadii ?? .uniform(BezelRadii.standardWindowCorner) }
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
    package enum Activation: Hashable, Sendable {
        case current(UInt64)
        case transitioning
        case unavailable
    }

    // --- [PROPERTIES]

    public let displayUUID: UUID
    public let spaces: [SpaceRecord]
    package let activation: Activation

    public var currentSpaceID: UInt64? {
        switch activation {
        case .current(let id): id
        case .transitioning, .unavailable: nil
        }
    }

    init(displayUUID: UUID, spaces: [SpaceRecord], activation: Activation) {
        self.displayUUID = displayUUID
        self.spaces = spaces
        self.activation = activation
    }

    init(displayUUID: UUID, spaces: [SpaceRecord], currentSpaceID: UInt64? = nil) {
        let activation = currentSpaceID.flatMap { id in spaces.contains { $0.id == id } ? Activation.current(id) : nil } ?? .unavailable
        self.init(displayUUID: displayUUID, spaces: spaces, activation: activation)
    }

    func spaceID(for target: NativeSpaceTarget) -> UInt64? {
        let current = spaces.firstIndex { space in space.id == currentSpaceID }
        let index: Int? =
            switch target {
            case .space(let ordinal): ordinal > 0 ? ordinal - 1 : nil
            case .previous: current.map { current in current - 1 }
            case .next: current.map { current in current + 1 }
            case .spaceID(let id): spaces.firstIndex { space in space.id == id }
            }
        return switch index {
        case let index? where spaces.indices.contains(index) && spaces[index].id != 0: spaces[index].id
        default: nil
        }
    }
}

public struct WindowFilterPolicy: Codable, Equatable, Sendable {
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

    package func matches(_ record: WindowRecord, processName: String? = nil) -> Bool {
        allowedLevels.contains(record.level) && !excludedPIDs.contains(record.ownerPID) && processName.map(excludedProcessNames.contains) != true && record.alpha >= minimumAlpha
            && record.bounds.width >= minSize.width && record.bounds.height >= minSize.height && record.tags.isDisjoint(with: excludedTags)
            && (anyOfTags.isEmpty || (record.hasPrivateMetadata && !record.tags.isDisjoint(with: anyOfTags))) && (!excludeChildren || (record.hasPrivateMetadata && record.parentID == nil))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

extension ServerConnection {
    // --- [WINDOWS]

    package func observedWindows(_ ids: [CGWindowID] = [], reading fields: WindowRecord.Fields = .all) -> [WindowRecord]? { withQueryConnection { queryID in transport.windows(queryID, ids, fields) } }

    package func windows(_ ids: [CGWindowID] = [], reading fields: WindowRecord.Fields = .all) -> [WindowRecord] { observedWindows(ids, reading: fields) ?? [] }

    package func window(id: CGWindowID, reading fields: WindowRecord.Fields = .all) -> WindowRecord? {
        id == kCGNullWindowID ? nil : windows([id], reading: fields).first { record in record.id == id }
    }

    package func windows(matching policy: WindowFilterPolicy, on spaceID: UInt64? = nil, reading fields: WindowRecord.Fields = []) -> [WindowRecord] {
        let records = windows(reading: fields.union(spaceID == nil ? [] : .spaces)).filter { record in spaceID.map(record.spaceIDs.contains) ?? true }
        let owners: Set<pid_t> = policy.excludedProcessNames.isEmpty ? [] : Set(records.map(\.ownerPID))
        let names = Dictionary(uniqueKeysWithValues: owners.compactMap { pid in processDisplayName(of: pid).map { name in (pid, name) } })
        return records.filter { record in policy.matches(record, processName: names[record.ownerPID]) }
    }

    package func window(at point: CGPoint, excluding excludedID: CGWindowID? = nil) -> WindowRecord? {
        let hit = hit(at: point).flatMap { hit in hit.id == excludedID ? nil : window(id: hit.id) }
        return hit ?? windows(reading: [.onscreen]).first { record in record.id != excludedID && record.bounds.contains(point) && record.acceptsPointerInput }
    }

    package func hit(at point: CGPoint) -> WindowHit? { withQueryConnection { queryID in transport.windowAt(point, queryID) } }

    // --- [SPACES]

    package func managedDisplays() -> [ManagedDisplayRecord] { withQueryConnection(transport.managedDisplays) }

    package func currentSpacesByDisplay() -> [UUID: UInt64] {
        Dictionary(managedDisplays().compactMap { display in display.currentSpaceID.map { spaceID in (display.displayUUID, spaceID) } }, uniquingKeysWith: { first, _ in first })
    }

    package func spaceIDs(for windowID: CGWindowID, options: UInt32 = 0x7) -> [UInt64] { spaceMembership(of: windowID, options: options) ?? [] }

    func spaceMembership(of windowID: CGWindowID, options: UInt32 = 0x7) -> [UInt64]? {
        windowID == kCGNullWindowID ? nil : withQueryConnection { queryID in transport.windowSpaces(queryID, windowID, options) }
    }

    private func destination(of target: NativeSpaceTarget, on displayUUID: UUID?) async throws(DomainError<WindowServerReason>) -> (display: UUID, space: UInt64, current: UInt64?) {
        let layout = await transport.spaceLayout()
        let displays = managedDisplays()
        let candidates: [ManagedDisplayRecord] =
            switch (layout, displayUUID, target) {
            case (.shared(let primary), _, _): primary.flatMap { uuid in displays.first { display in display.displayUUID == uuid } }.map { [$0] } ?? displays
            case (.separate, let uuid?, _): displays.filter { display in display.displayUUID == uuid }
            case (.separate, nil, .spaceID(let id)): displays.filter { display in display.spaces.contains { space in space.id == id } }
            case (.separate, nil, .space), (.separate, nil, .previous), (.separate, nil, .next): displays
            }
        let display = candidates.count == 1 ? candidates.first : nil
        switch display?.activation {
        case .some(.transitioning): throw .init(subject: "managed display is switching Spaces", reason: .refused)
        case .some(.unavailable): throw .init(subject: "current managed Space", reason: .unanswered)
        case .some(.current), nil: break
        }
        return switch (display, display?.spaceID(for: target), candidates.isEmpty) {
        case let (display?, spaceID?, _): (display.displayUUID, spaceID, display.currentSpaceID)
        case (_?, nil, _): throw DomainError<WindowServerReason>(subject: "native space \(target)", reason: .refused)
        case (nil, _, true): throw DomainError<WindowServerReason>(subject: "managed display", reason: .absent)
        case (nil, _, false): throw DomainError<WindowServerReason>(subject: "ambiguous managed display", reason: .refused)
        }
    }

    package func switchSpace(
        to target: NativeSpaceTarget, settlingWithin timeout: Duration, on displayUUID: UUID? = nil, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(DomainError<WindowServerReason>) {
        let subject = "native space \(target)"
        try DomainError<WindowServerReason>.catching(subject: subject) { try Task.checkCancellation() }
        let resolved = try await destination(of: target, on: displayUUID)
        try DomainError<WindowServerReason>.catching(subject: subject) { try Task.checkCancellation() }

        switch resolved.current {
        case resolved.space: return
        default:
            let events = transport.spaceChanges()
            let submitted = transport.setCurrentSpace(sharedConnectionID, resolved.display, resolved.space)
            try DomainError<WindowServerReason>.check(submitted ? .success : .cannotComplete, subject: "SLSManagedDisplaySetCurrentSpace(\(resolved.space))")
            let active: @Sendable () -> Bool = { [self] in managedDisplays().first { display in display.displayUUID == resolved.display }?.currentSpaceID == resolved.space }
            let observed =
                switch (active(), timeout > .zero) {
                case (true, _): true
                case (false, false): false
                case (false, true):
                    await Task.withTimeout(timeout, clock: clock) { await merge(events, AsyncTimerSequence(interval: .milliseconds(32), clock: clock).map { _ in () }).contains { _ in active() } }
                        == true
                }
            try DomainError<WindowServerReason>.catching(subject: subject) { try Task.checkCancellation() }
            switch observed || active() {
            case true: ()
            case false: throw .init(subject: subject, reason: .unansweredMayHaveRun)
            }
        }
    }

    package func submitSpaceVisibility(_ visible: Bool, spaceIDs: [UInt64]) throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(
            spaceIDs.isEmpty || transport.setSpacesVisible(sharedConnectionID, spaceIDs, visible) ? .success : .cannotComplete, subject: visible ? "SLSShowSpaces" : "SLSHideSpaces")
    }
}

extension SkyLightRegistry {
    // --- [WINDOWS]

    static func windows(_ ids: [CGWindowID], reading fields: WindowRecord.Fields, on connectionID: Int32) -> [WindowRecord]? {
        let hasRequiredFields =
            SLSWindowIteratorAdvance != nil && SLSWindowIteratorGetWindowID != nil && SLSWindowIteratorGetPID != nil && SLSWindowIteratorGetBounds != nil && SLSWindowIteratorGetLevel != nil
            && SLSWindowIteratorGetAlpha != nil && (!fields.contains(.onscreen) || SLSWindowIteratorGetAttributes != nil)
        let windows: SLSWindowIterator? = unsafe (SLSWindowQueryWindows?(connectionID, ids as CFArray, fields.query)?.takeRetainedValue()).flatMap { result in
            unsafe SLSWindowQueryResultCopyWindows?(result)?.takeRetainedValue()
        }
        return (hasRequiredFields ? windows : nil).map { windows in
            sequence(state: windows) { iterator in SLSWindowIteratorAdvance?(iterator) == true ? iterator : nil }.compactMap { window in
                (SLSWindowIteratorGetWindowID?(window)).flatMap { id -> WindowRecord? in
                    let record = WindowRecord(window, id: id, reading: fields)
                    return id != kCGNullWindowID && (!fields.contains(.onscreen) || record.isOrderedIn) ? record : nil
                }
            }
        } ?? publicWindows(ids, reading: fields)
    }

    static func publicWindows(_ ids: [CGWindowID], reading fields: WindowRecord.Fields = []) -> [WindowRecord]? {
        let listing: CGWindowListOption = fields.contains(.onscreen) ? .optionOnScreenOnly : .optionAll
        let descriptions: CFArray?
        switch ids.isEmpty {
        case true: descriptions = CGWindowListCopyWindowInfo(listing, kCGNullWindowID)
        case false:
            // Window Services expects raw CGWindowID values in this array.
            var addresses = unsafe ids.map { unsafe UnsafeRawPointer(bitPattern: Int($0)) }
            descriptions = addresses.withUnsafeMutableBufferPointer { buffer in
                let encoded: CFArray? = unsafe CFArrayCreate(nil, buffer.baseAddress, buffer.count, nil)
                return encoded.flatMap(CGWindowListCreateDescriptionFromArray)
            }
        }
        return (descriptions as? [[String: Any]]).map { rows in rows.compactMap { WindowRecord($0, reading: fields) } }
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
        let fields: WindowRecord.Fields = [.spaces, .managedDisplays]
        let displays: SLSManagedDisplayIterator? = unsafe (SLSWindowQueryWindows?(connectionID, [] as CFArray, fields.query)?.takeRetainedValue()).flatMap { result in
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
                    let rows = spaces(unsafe SLSManagedDisplayIteratorCopyManagedSpaces?(display)?.takeRetainedValue())
                    let activation: ManagedDisplayRecord.Activation =
                        switch SLSManagedDisplayIsAnimating?(connectionID, identity) {
                        case .some(true): .transitioning
                        case .some(false):
                            (SLSManagedDisplayGetCurrentSpace?(connectionID, identity)).flatMap { current in rows.contains { $0.id == current } ? .current(current) : nil } ?? .unavailable
                        case nil: .unavailable
                        }
                    return ManagedDisplayRecord(displayUUID: uuid, spaces: rows, activation: activation)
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
    fileprivate init?(_ window: [String: Any], reading fields: Fields) {
        let id = window[kCGWindowNumber as String] as? CGWindowID
        let owner = window[kCGWindowOwnerPID as String] as? pid_t
        let bounds = (window[kCGWindowBounds as String] as? [String: Any]).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        let appearance = (window[kCGWindowLayer as String] as? Int32, window[kCGWindowAlpha as String] as? Float)
        switch (id, owner, bounds, appearance) {
        case let (id?, owner?, bounds?, (level?, alpha?)) where id != kCGNullWindowID && owner > 0:
            self.init(id: id, ownerPID: owner, bounds: bounds)
            hasPrivateMetadata = false
            self.level = level
            self.alpha = alpha
            title = fields.contains(.title) ? window[kCGWindowName as String] as? String : nil
            attributes = window[kCGWindowIsOnscreen as String] as? Bool == true ? 1 << 1 : 0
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
        attributes = SLSWindowIteratorGetAttributes?(window) ?? 0
        tags = WindowTags(rawValue: SLSWindowIteratorGetTags?(window) ?? 0)
        cornerRadii = radii.count == 4 ? BezelRadii(topLeading: radii[0], topTrailing: radii[1], bottomLeading: radii[3], bottomTrailing: radii[2]) : nil
        spaceIDs = fields.contains(.spaces) ? SkyLightRegistry.spaces(unsafe SLSWindowIteratorCopySpaces?(window)?.takeRetainedValue()).map(\.id) : []
    }
}
