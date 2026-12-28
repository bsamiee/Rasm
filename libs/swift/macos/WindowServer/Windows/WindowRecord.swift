internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Desktop
internal import Foundation
public import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowSelection: Equatable, Sendable {
    case all
    case onscreen
    case ids([CGWindowID])
    case above(CGWindowID, includingReference: Bool = false)
    case below(CGWindowID, includingReference: Bool = false)

    fileprivate func quartz(excludingDesktopElements: Bool = false) -> (CGWindowListOption, CGWindowID)? {
        let selection: (options: CGWindowListOption, reference: CGWindowID)? =
            switch self {
            case .all: (.optionAll, kCGNullWindowID)
            case .onscreen: (.optionOnScreenOnly, kCGNullWindowID)
            case .above(let reference, false): (.optionOnScreenAboveWindow, reference)
            case .above(let reference, true): ([.optionOnScreenAboveWindow, .optionIncludingWindow], reference)
            case .below(let reference, false): (.optionOnScreenBelowWindow, reference)
            case .below(let reference, true): ([.optionOnScreenBelowWindow, .optionIncludingWindow], reference)
            case .ids: nil
            }
        return switch (selection, excludingDesktopElements) {
        case (let selected?, true): (selected.options.union(.excludeDesktopElements), selected.reference)
        default: selection
        }
    }
}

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
    public static let avoidsCapture = Self(rawValue: 1 << 37)
    public static let ignoreForExpose = Self(rawValue: 1 << 38)
    public static let hidden = Self(rawValue: 1 << 39)
    public static let includeInCycle = Self(rawValue: 1 << 40)
    public static let fullscreen = Self(rawValue: 1 << 42)
    public static let superSticky = Self(rawValue: 1 << 44)
    public static let attachesToMenuBar = Self(rawValue: 1 << 46)
    public static let neverSticky = Self(rawValue: 1 << 48)
    public static let desktopPicture = Self(rawValue: 1 << 49)
    public static let neverFlattenDuringSwipes = Self(rawValue: 1 << 55)
    public static let fullscreenCapable = Self(rawValue: 1 << 56)
    public static let fullscreenTileCapable = Self(rawValue: 1 << 57)
    public static let minimized = Self(rawValue: 1 << 60)

    public let rawValue: UInt64
}

public struct WindowHit: Hashable, Sendable {
    public let id: CGWindowID
    public let ownerConnection: Int32
    public let localPoint: CGPoint
}

@MemberwiseInit(.public) public struct WindowRecord: Hashable, Sendable, Identifiable {
    public struct Metadata: Hashable, Sendable {
        public let ownerName: String?
        public let backingStore: CGWindowBackingType?
        public let sharingState: CGWindowSharingType?
        public let memoryUsage: UInt64?
        public let isInVideoMemory: Bool?
        public let isOnscreen: Bool?

        fileprivate init(_ window: [String: Any]) {
            ownerName = window[kCGWindowOwnerName as String] as? String
            backingStore = (window[kCGWindowStoreType as String] as? UInt32).flatMap(CGWindowBackingType.init(rawValue:))
            sharingState = (window[kCGWindowSharingState as String] as? UInt32).flatMap(CGWindowSharingType.init(rawValue:))
            memoryUsage = window[kCGWindowMemoryUsage as String] as? UInt64
            isInVideoMemory = window[kCGWindowBackingLocationVideoMemory as String] as? Bool
            isOnscreen = window[kCGWindowIsOnscreen as String] as? Bool
        }
    }

    @MemberwiseInit(.public) public struct Fields: OptionSet, Hashable, Sendable {
        public static let spaces = Self(rawValue: 1 << 0)
        public static let title = Self(rawValue: 1 << 1)
        public static let cornerRadii = Self(rawValue: 1 << 2)
        public static let metadata = Self(rawValue: 1 << 3)
        public static let standard: Self = [.spaces, .title, .cornerRadii]
        public static let all = standard.union(.metadata)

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
    @Init(.ignore) public internal(set) var metadata: Metadata? = nil
    @Init(.ignore) var hasPrivateMetadata: Bool = true
    @Init(.ignore) package private(set) var hasParentInformation: Bool = true

    private var observedTags: WindowTags? {
        switch hasPrivateMetadata {
        case true: tags
        case false: nil
        }
    }

    public var isMinimized: Bool? { observedTags.map { $0.contains(.minimized) } }

    public var isHidden: Bool? { observedTags.map { $0.contains(.hidden) } }

    public var isFullscreen: Bool? { observedTags.map { $0.contains(.fullscreen) } }

    public var isSticky: Bool? { observedTags.map { !$0.isDisjoint(with: [.sticky, .superSticky]) } }

    public var acceptsPointerInput: Bool { isOrderedIn && alpha > 0 && observedTags?.isDisjoint(with: [.hidden, .minimized, .ignoreEvents]) == true }

    package func sameOwner(as current: Self) -> Bool { id == current.id && current.isOwned(by: ownerPID, connection: ownerConnection) }

    func isOwned(by pid: pid_t, connection: Int32) -> Bool { ownerPID == pid && (connection == 0 || ownerConnection == connection) }
}

extension WindowRecord {
    public init(quartz window: [String: Any], reading fields: Fields = .all) throws(WindowServerError) {
        let bounds = (window[kCGWindowBounds as String] as? [String: Any]).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        self.init(
            id: try Self.required(kCGWindowNumber, window[kCGWindowNumber as String] as? CGWindowID) { $0 != kCGNullWindowID },
            ownerPID: try Self.required(kCGWindowOwnerPID, window[kCGWindowOwnerPID as String] as? pid_t) { $0 > 0 },
            bounds: try Self.required(kCGWindowBounds, bounds) { !$0.isNull && !$0.isInfinite && $0.origin.isFinite && $0.size.isFinite },
            level: try Self.required(kCGWindowLayer, window[kCGWindowLayer as String] as? Int32), title: fields.read(.title, window[kCGWindowName as String] as? String),
            alpha: try Self.required(kCGWindowAlpha, window[kCGWindowAlpha as String] as? Float, (0...1).contains), isOrderedIn: window[kCGWindowIsOnscreen as String] as? Bool == true)
        hasPrivateMetadata = false
        hasParentInformation = false
        metadata = fields.read(.metadata, Metadata(window))
    }

    private static func required<Value>(_ key: CFString, _ value: Value?, _ accepts: (Value) -> Bool = { _ in true }) throws(WindowServerError) -> Value {
        switch value {
        case let value? where accepts(value): value
        case .some, nil: throw .invalidValue(.text(key as String))
        }
    }

    fileprivate init?(_ window: SLSWindowIterator, id: CGWindowID, reading fields: Fields, on connection: Int32) {
        let pid = SLSWindowIteratorGetPID?(window) ?? 0
        let bounds = SLSWindowIteratorGetBounds?(window) ?? .null
        let opacity = SLSWindowIteratorGetAlpha?(window) ?? Self.alpha(of: id, on: connection)
        switch (pid, bounds, opacity) {
        case (1..., let bounds, let alpha?) where !bounds.isNull && !bounds.isInfinite && alpha.isFinite: self.init(id: id, ownerPID: pid, bounds: bounds, alpha: alpha)
        default: return nil
        }
        let radii = fields.read(.cornerRadii, unsafe SLSWindowIteratorGetResolvedCornerRadii?(window)?.takeRetainedValue() as? [NSNumber])?.map(\.doubleValue)
        hasPrivateMetadata = SLSWindowIteratorGetTags != nil
        (parentID, hasParentInformation) =
            switch SLSWindowIteratorGetParentID?(window) {
            case nil: (nil, false)
            case kCGNullWindowID?: (nil, true)
            case let parent?: (parent, true)
            }
        ownerConnection = SLSWindowIteratorGetOwner?(window) ?? Self.owner(of: id, on: connection)
        level = SLSWindowIteratorGetLevel?(window) ?? 0
        title = fields.read(.title, unsafe SLSWindowIteratorCopyTitle?(window)?.takeRetainedValue() as String?)
        isOrderedIn = (SLSWindowIteratorGetAttributes?(window) ?? 0) & (1 << 1) != 0
        tags = WindowTags(rawValue: SLSWindowIteratorGetTags?(window) ?? 0)
        cornerRadii =
            switch radii {
            case let values? where values.count == 4: BezelRadii(topLeading: values[0], topTrailing: values[1], bottomLeading: values[3], bottomTrailing: values[2])
            default: nil
            }
        spaceIDs = fields.read(.spaces, ServerTransport.spaceRecords(unsafe SLSWindowIteratorCopySpaces?(window)?.takeRetainedValue())?.map(\.id))
    }

    private static func alpha(of id: CGWindowID, on connection: Int32) -> Float? {
        var alpha: Float = 0
        return switch unsafe SLSGetWindowAlpha?(connection, id, &alpha) {
        case .success?: alpha
        default: nil
        }
    }

    static func owner(of id: CGWindowID, on connection: Int32) -> Int32 {
        var owner: Int32 = 0
        return switch unsafe SLSGetWindowOwner?(connection, id, &owner) {
        case .success?: owner
        default: 0
        }
    }

    fileprivate func supplementing(_ description: Self?) -> Self {
        switch description {
        case let descriptor? where descriptor.ownerPID == ownerPID:
            var record = self
            record.metadata = descriptor.metadata
            record.title = title ?? descriptor.title
            return record
        case .some, nil: return self
        }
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
            && record.bounds.width >= minSize.width && record.bounds.height >= minSize.height && (record.hasPrivateMetadata || excludedTags.isEmpty && anyOfTags.isEmpty)
            && record.tags.isDisjoint(with: excludedTags) && (anyOfTags.isEmpty || !record.tags.isDisjoint(with: anyOfTags))
            && (!excludeChildren || (record.hasParentInformation && record.parentID == nil))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [QUERIES]

extension OptionSet where Element == Self {
    func read<Value>(_ field: Self, _ value: @autoclosure () -> Value?) -> Value? {
        switch contains(field) {
        case true: value()
        case false: nil
        }
    }
}

extension Sequence where Element == WindowRecord { var ownerProcesses: [pid_t: ProcessInstance] { Set(map(\.ownerPID)).keyed(by: \.self).compactMapValues { try? ProcessInstance(of: $0) } } }

extension ServerConnection {
    public static var stackedWindowIDs: [CGWindowID] { ServerTransport.windowIDs(.onscreen) ?? [] }

    public static func windowIDs(_ selection: WindowSelection = .all, excludingDesktopElements: Bool = false) throws(WindowServerError) -> [CGWindowID] {
        switch ServerTransport.windowIDs(selection, excludingDesktopElements: excludingDesktopElements) {
        case let ids?: ids
        case nil: throw .unanswered
        }
    }

    public func windows(
        _ selection: WindowSelection = .all, excludingDesktopElements: Bool = false, matching policy: WindowFilterPolicy? = nil, on spaceID: SpaceRecord.ID? = nil,
        reading fields: WindowRecord.Fields = .standard
    ) throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> {
        let wanted = spaceID.map { _ in fields.union(.spaces) } ?? fields
        let records = try withQueryConnection { queryID throws(WindowServerError) -> [WindowRecord] in
            let result: [WindowRecord]? =
                switch selection {
                case .ids(let ids) where ids.allSatisfy({ $0 == kCGNullWindowID }): []
                default: transport.windows(queryID, selection, excludingDesktopElements, wanted)
                }
            return switch result {
            case nil: throw .unanswered
            case let windows?:
                wanted.read(
                    .spaces,
                    windows.map { window in
                        var window = window
                        window.spaceIDs = window.spaceIDs ?? transport.windowSpaces(queryID, window.id, SpaceScope.all.rawValue)
                        return window
                    }) ?? windows
            }
        }
        let listed = IdentifiedArray(records) { first, _ in first }
        let present = spaceID.map { space in listed.filter { record in record.spaceIDs?.contains(space) == true } } ?? listed
        return policy.map { policy -> IdentifiedArrayOf<WindowRecord> in
            let names: [pid_t: String] =
                switch policy.excludedProcessNames {
                case []: [:]
                default: Dictionary(uniqueKeysWithValues: Set(present.map(\.ownerPID)).compactMap { pid in processDisplayName(of: pid).map { (pid, $0) } })
                }
            return present.filter { record in policy.matches(record, processName: names[record.ownerPID]) }
        } ?? present
    }

    public func window(id: CGWindowID, reading fields: WindowRecord.Fields = .standard) throws(WindowServerError) -> WindowRecord? { try windows(.ids([id]), reading: fields)[id: id] }

    public func placements(of windows: [CGWindowID]) throws(WindowServerError) -> [CGWindowID: CGRect] {
        let ids = windows.filter { $0 != kCGNullWindowID }
        return try withQueryConnection { connection throws(WindowServerError) in
            switch transport.placements(ids, connection) {
            case let frames?: frames
            case nil:
                switch transport.windows(connection, .ids(ids), false, []) {
                case let records?: Dictionary(records.map { ($0.id, $0.bounds) }, uniquingKeysWith: { first, _ in first })
                case nil: throw .unanswered
                }
            }
        }
    }

    public func setAlpha(_ alpha: Float, for window: WindowRecord, synchronous: Bool = false) throws(WindowServerError) {
        switch alpha {
        case 0...1: try performTransaction([.alpha(currentWindow(matching: window).id, alpha)], synchronous: synchronous)
        default: throw .invalidValue(.number(Double(alpha)))
        }
    }

    public func window(at point: CGPoint) throws(WindowServerError) -> WindowRecord? {
        let hit = hit(at: point)
        let record = try hit.flatMap { result throws(WindowServerError) in try window(id: result.id) }
        return switch (hit, record) {
        case (let hit?, let record?) where hit.ownerConnection == 0 || hit.ownerConnection == record.ownerConnection: record
        case (.some, _): nil
        case (nil, _): try windows(.onscreen, reading: []).first { record in record.bounds.contains(point) && record.acceptsPointerInput }
        }
    }

    @MainActor public static func appKitWindowNumber(at point: CGPoint, belowWindowNumber number: Int = 0) -> Int? {
        let hit = NSWindow.windowNumber(at: point.applying(.quartzToAppKit), belowWindowWithWindowNumber: number)
        return hit > 0 ? hit : nil
    }

    @MainActor public func window(at point: CGPoint, below id: CGWindowID) throws(WindowServerError) -> WindowRecord? {
        try windows(id == kCGNullWindowID ? .onscreen : .below(id)).first { record in record.bounds.contains(point) && record.acceptsPointerInput }
    }

    public func hit(at point: CGPoint) -> WindowHit? { try? withQueryConnection { queryID in transport.windowAt(point, queryID) } }
}

// --- [NATIVE_ENUMERATION]

extension ServerTransport {
    static func windows(_ selection: WindowSelection, excludingDesktopElements: Bool, reading fields: WindowRecord.Fields, on connectionID: Int32) -> [WindowRecord]? {
        let listed: [CGWindowID]? =
            switch selection {
            case .ids(let ids) where !excludingDesktopElements: Array(ids.filter { $0 != kCGNullWindowID }.uniqued())
            default: windowIDs(selection, excludingDesktopElements: excludingDesktopElements)
            }
        switch (selection, excludingDesktopElements, listed) {
        case (.all, false, _):
            switch nativeWindows(reading: fields, on: connectionID) {
            case let primary?:
                let listed = listed ?? []
                let observed = Set(primary.map(\.id))
                let missing = listed.filter { !observed.contains($0) }
                let added = nativeWindows(missing, reading: fields, on: connectionID) ?? []
                return records(Array((listed + primary.map(\.id)).uniqued()), from: primary + added, reading: fields)
            case nil: return publicWindows(.all, reading: fields)
            }
        case (_, _, let ids?): return records(ids, from: nativeWindows(ids, reading: fields, on: connectionID), reading: fields)
        case (_, _, nil): return nil
        }
    }

    private static func records(_ ids: [CGWindowID], from native: [WindowRecord]?, reading fields: WindowRecord.Fields) -> [WindowRecord]? {
        let observed = Dictionary((native ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let requiresTitle = fields.contains(.title) && (unsafe SLSWindowIteratorCopyTitle == nil)
        let unresolved = ids.filter { fields.contains(.metadata) || requiresTitle || observed[$0] == nil }
        let copied = publicWindows(.ids(unresolved), reading: fields)
        switch copied {
        case nil where observed.isEmpty: return nil
        default:
            let descriptions = (copied ?? []).keyed(by: \.id) { _, first, _ in first }
            return ids.compactMap { id in observed[id]?.supplementing(descriptions[id]) ?? descriptions[id] }
        }
    }

    private static func nativeWindows(_ ids: [CGWindowID]? = nil, reading fields: WindowRecord.Fields, on connectionID: Int32) -> [WindowRecord]? {
        let available = SLSWindowIteratorGetPID != nil && SLSWindowIteratorGetBounds != nil && SLSWindowIteratorGetLevel != nil && SLSWindowIteratorGetAttributes != nil
        return available ? query(ids, on: connectionID, options: fields.read(.spaces, 1 << 2) ?? 0) { window, id in WindowRecord(window, id: id, reading: fields, on: connectionID) } : nil
    }

    static func placements(of ids: [CGWindowID], on connection: Int32) -> [CGWindowID: CGRect]? {
        SLSWindowIteratorGetBounds.flatMap { bounds in
            query(ids, on: connection) { window, id in (id, bounds(window)) }.map { Dictionary($0, uniquingKeysWith: { first, _ in first }) }
        }
    }

    private static func query<Value>(_ ids: [CGWindowID]?, on connectionID: Int32, options: UInt64 = 0, reading read: (SLSWindowIterator, CGWindowID) -> Value?) -> [Value]? {
        switch (ids, SLSWindowIteratorAdvance, SLSWindowIteratorGetWindowID) {
        case (let selection?, _, _) where selection.isEmpty: return []
        case (_, let advance?, let identify?):
            let result = unsafe SLSWindowQueryWindows?(connectionID, (ids ?? []) as CFArray, options)?.takeRetainedValue()
            let iterator = result.flatMap { unsafe SLSWindowQueryResultCopyWindows?($0)?.takeRetainedValue() }
            return iterator.map { window in
                sequence(state: window) { current -> CGWindowID? in
                    switch advance(current) {
                    case true: identify(current)
                    case false: nil
                    }
                }.compactMap { id in
                    switch id {
                    case kCGNullWindowID: nil
                    default: read(window, id)
                    }
                }
            }
        default: return nil
        }
    }

    static func windowIDs(_ selection: WindowSelection, excludingDesktopElements: Bool = false) -> [CGWindowID]? {
        switch selection {
        case .ids(let ids) where ids.allSatisfy({ $0 == kCGNullWindowID }): []
        case .ids(let ids):
            windowIDs(.all, excludingDesktopElements: excludingDesktopElements).map { listed in
                let included = Set(listed)
                return Array(ids.filter(included.contains).uniqued())
            }
        default:
            selection.quartz(excludingDesktopElements: excludingDesktopElements).flatMap { options, reference in cg_window_list_create(options, reference) }.map { list in
                (0..<CFArrayGetCount(list)).map { index in unsafe CGWindowID(truncatingIfNeeded: UInt(bitPattern: CFArrayGetValueAtIndex(list, index))) }
            }
        }
    }

    static func publicWindows(_ selection: WindowSelection, reading fields: WindowRecord.Fields = []) -> [WindowRecord]? {
        let descriptions: CFArray?
        switch selection {
        case .ids(let ids):
            switch ids.filter({ $0 != kCGNullWindowID }) {
            case []: return []
            case let valid:
                var pointers = unsafe valid.map { id in unsafe UnsafeRawPointer(bitPattern: Int(id)) }
                descriptions = pointers.withUnsafeMutableBufferPointer { buffer in unsafe CFArrayCreate(nil, buffer.baseAddress, buffer.count, nil).flatMap(CGWindowListCreateDescriptionFromArray) }
            }
        default: descriptions = selection.quartz().flatMap { options, reference in CGWindowListCopyWindowInfo(options, reference) }
        }
        return (descriptions as? [[String: Any]]).flatMap { rows in
            let records = rows.compactMap { try? WindowRecord(quartz: $0, reading: fields) }
            return records.isEmpty && !rows.isEmpty ? nil : records
        }
    }

    static func window(at point: CGPoint, on connectionID: Int32) -> WindowHit? {
        unsafe hit { local, window, owner in unsafe SLSFindWindowByGeometry?(connectionID, 0, 1, 0, [point], local, window, owner) }
            ?? hit { local, window, owner in unsafe SLSFindWindowAndOwner?(connectionID, 0, 1, 0, [point], local, window, owner) }
    }

    @unsafe private static func hit(_ find: (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<Int32>) -> CGError?) -> WindowHit? {
        var (local, window, owner) = (CGPoint.zero, kCGNullWindowID, Int32.zero)
        return switch unsafe find(&local, &window, &owner) {
        case .success? where window != kCGNullWindowID: WindowHit(id: window, ownerConnection: owner, localPoint: local)
        default: nil
        }
    }
}
