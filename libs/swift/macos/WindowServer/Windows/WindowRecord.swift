internal import AccessibilityControl
internal import Algorithms
internal import AppKit
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Desktop
internal import Encoding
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

    fileprivate var isEmpty: Bool {
        switch self {
        case .ids(let ids): ids.allSatisfy { $0 == kCGNullWindowID }
        case .all, .onscreen, .above, .below: false
        }
    }

    fileprivate func quartz(excludingDesktopElements: Bool = false) -> (CGWindowListOption, CGWindowID)? {
        let selection: (options: CGWindowListOption, reference: CGWindowID)? =
            switch self {
            case .all: (.optionAll, kCGNullWindowID)
            case .onscreen: (.optionOnScreenOnly, kCGNullWindowID)
            case .above(let reference, let isIncluded): (isIncluded ? [.optionOnScreenAboveWindow, .optionIncludingWindow] : .optionOnScreenAboveWindow, reference)
            case .below(let reference, let isIncluded): (isIncluded ? [.optionOnScreenBelowWindow, .optionIncludingWindow] : .optionOnScreenBelowWindow, reference)
            case .ids: nil
            }
        return selection.map { options, reference in (excludingDesktopElements ? options.union(.excludeDesktopElements) : options, reference) }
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
            backingStore = ServerTransport.integer(window[kCGWindowStoreType as String]).flatMap(CGWindowBackingType.init(rawValue:))
            sharingState = ServerTransport.integer(window[kCGWindowSharingState as String]).flatMap(CGWindowSharingType.init(rawValue:))
            memoryUsage = ServerTransport.integer(window[kCGWindowMemoryUsage as String])
            isInVideoMemory = WindowRecord.flag(window[kCGWindowBackingLocationVideoMemory as String])
            isOnscreen = WindowRecord.flag(window[kCGWindowIsOnscreen as String])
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

    public var isMinimized: Bool? { observedTags.map { $0.contains(.minimized) } }
    public var isHidden: Bool? { observedTags.map { $0.contains(.hidden) } }
    public var isFullscreen: Bool? { observedTags.map { $0.contains(.fullscreen) } }
    public var isSticky: Bool? { observedTags.map { !$0.isDisjoint(with: [.sticky, .superSticky]) } }

    public var acceptsPointerInput: Bool { isOrderedIn && alpha > 0 && observedTags?.isDisjoint(with: [.hidden, .minimized, .ignoreEvents]) == true }

    private var observedTags: WindowTags? { hasPrivateMetadata ? tags : nil }

    package func sameOwner(as current: Self) -> Bool { id == current.id && current.isOwned(by: ownerPID, connection: ownerConnection) }
    func isOwned(by pid: pid_t, connection: Int32) -> Bool { ownerPID == pid && (connection == 0 || ownerConnection == connection) }
    fileprivate func receives(_ hit: WindowHit) -> Bool { id == hit.id && hit.ownerConnection != 0 && hit.ownerConnection == ownerConnection && acceptsPointerInput }
}

extension WindowRecord {
    public init(quartz window: [String: Any], reading fields: Fields = .all) throws(WindowServerError) {
        let bounds = (window[kCGWindowBounds as String] as? [String: Any]).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        let alpha = (window[kCGWindowAlpha as String] as? NSNumber).flatMap { JSONValue($0).double }
        self.init(
            id: try Self.required(kCGWindowNumber, Self.number(window[kCGWindowNumber as String])) { $0 != kCGNullWindowID },
            ownerPID: try Self.required(kCGWindowOwnerPID, ServerTransport.integer(window[kCGWindowOwnerPID as String])) { $0 > 0 }, bounds: try Self.required(kCGWindowBounds, bounds, \.isMeasured),
            level: try Self.required(kCGWindowLayer, ServerTransport.integer(window[kCGWindowLayer as String])), title: fields.read(.title, window[kCGWindowName as String] as? String),
            alpha: try Float(Self.required(kCGWindowAlpha, alpha, (0...1).contains)), isOrderedIn: Self.flag(window[kCGWindowIsOnscreen as String]) == true)
        hasPrivateMetadata = false
        hasParentInformation = false
        metadata = fields.read(.metadata, Metadata(window))
    }

    fileprivate init?(_ window: SLSWindowIterator, id: CGWindowID, reading fields: Fields, on connection: Int32) {
        let pid = SLSWindowIteratorGetPID?(window) ?? 0
        let bounds = SLSWindowIteratorGetBounds?(window) ?? .null
        let opacity = SLSWindowIteratorGetAlpha?(window) ?? Self.alpha(of: id, on: connection)
        switch (pid, bounds, opacity) {
        case (1..., let bounds, let alpha?) where bounds.isMeasured && (0...1).contains(alpha): self.init(id: id, ownerPID: pid, bounds: bounds, alpha: alpha)
        default: return nil
        }
        let radii = fields.read(.cornerRadii, unsafe SLSWindowIteratorGetResolvedCornerRadii?(window)?.takeRetainedValue() as? [NSNumber])?.map { JSONValue($0).double ?? .nan }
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
        cornerRadii = radii.flatMap { radii in
            radii.count == 4 && radii.allSatisfy({ $0.isFinite && $0 >= 0 }) ? BezelRadii(topLeading: radii[0], topTrailing: radii[1], bottomLeading: radii[3], bottomTrailing: radii[2]) : nil
        }
        spaceIDs = fields.read(.spaces, ServerTransport.spaceRecords(unsafe SLSWindowIteratorCopySpaces?(window)?.takeRetainedValue())?.map(\.id))
    }

    static func owner(of id: CGWindowID, on connection: Int32) -> Int32 {
        var owner: Int32 = 0
        return unsafe SLSGetWindowOwner?(connection, id, &owner) == .success ? owner : 0
    }

    fileprivate func supplementing(_ description: Self?, requiresTitle: Bool) -> Self {
        let descriptor = description?.ownerPID == ownerPID ? description : nil
        var record = self
        record.metadata = descriptor?.metadata
        record.title = requiresTitle ? descriptor?.title : title
        return record
    }

    private static func flag(_ value: Any?) -> Bool? { (value as? NSNumber).flatMap { JSONValue($0).bool } }

    private static func number(_ value: Any?) -> CGWindowID? { ServerTransport.integer(value) ?? ServerTransport.integer(value).map(CGWindowID.init(bitPattern:)) }

    private static func required<Value>(_ key: CFString, _ value: Value?, _ accepts: (Value) -> Bool = { _ in true }) throws(WindowServerError) -> Value {
        try WindowServerError.require(value.flatMap { accepts($0) ? $0 : nil }, or: .invalidValue(.text(key as String)))
    }

    private static func alpha(of id: CGWindowID, on connection: Int32) -> Float? {
        var alpha: Float = 0
        return unsafe SLSGetWindowAlpha?(connection, id, &alpha) == .success ? alpha : nil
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

struct WindowOwner: Hashable, Sendable {
    let pid: pid_t
    let connection: Int32
    let process: ProcessInstance?

    init(pid: pid_t, connection: Int32, process: ProcessInstance?) { (self.pid, self.connection, self.process) = (pid, connection, process) }
    init(_ window: WindowRecord, process: ProcessInstance?) { self.init(pid: window.ownerPID, connection: window.ownerConnection, process: process) }

    func agrees(with other: Self) -> Bool {
        pid == other.pid && (connection == other.connection || [connection, other.connection].contains(0)) && (process == other.process || [process, other.process].contains(nil))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {

    // --- [LISTING]

    public static func windowIDs(_ selection: WindowSelection = .all, excludingDesktopElements: Bool = false) throws(WindowServerError) -> [CGWindowID] {
        try WindowServerError.require(ServerTransport.windowIDs(selection, excludingDesktopElements: excludingDesktopElements), or: .unanswered)
    }

    public func windows(
        _ selection: WindowSelection = .all, excludingDesktopElements: Bool = false, matching policy: WindowFilterPolicy? = nil, on spaceID: SpaceRecord.ID? = nil,
        reading fields: WindowRecord.Fields = .standard
    ) throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> {
        let wanted = spaceID.map { _ in fields.union(.spaces) } ?? fields
        let listed = try withQueryConnection { queryID throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> in
            let answer = selection.isEmpty ? [] : transport.windows(queryID, selection, excludingDesktopElements, wanted)
            var records = IdentifiedArray(try WindowServerError.require(answer, or: .unanswered)) { first, _ in first }
            let unplaced: [CGWindowID] = wanted.contains(.spaces) ? records.filter { record in record.spaceIDs == nil }.map(\.id) : []
            unplaced.forEach { id in
                let spaces = transport.windowSpaces(queryID, id, .all)
                records[id: id]?.spaceIDs = spaces
            }
            return records
        }
        let present = spaceID.map { space in listed.filter { record in record.spaceIDs?.contains(space) == true } } ?? listed
        return policy.map { policy in
            let owners = policy.excludedProcessNames.isEmpty ? [] : Set(present.map(\.ownerPID))
            let names = Dictionary(uniqueKeysWithValues: owners.compactMap { pid in processDisplayName(of: pid).map { (pid, $0) } })
            return present.filter { record in policy.matches(record, processName: names[record.ownerPID]) }
        } ?? present
    }

    public func window(id: CGWindowID, reading fields: WindowRecord.Fields = .standard) throws(WindowServerError) -> WindowRecord? { try windows(.ids([id]), reading: fields)[id: id] }

    public func placements(of windows: [CGWindowID]) throws(WindowServerError) -> [CGWindowID: CGRect] {
        let ids = Array(windows.lazy.filter { $0 != kCGNullWindowID }.uniqued())
        return try withQueryConnection { connection throws(WindowServerError) in
            let frames =
                ids.isEmpty
                ? [:]
                : transport.placements(ids, connection) ?? transport.windows(connection, .ids(ids), false, []).map { records in Dictionary(records.map { ($0.id, $0.bounds) }) { first, _ in first } }
            return try WindowServerError.require(frames, or: .unanswered)
        }
    }

    // --- [HIT_TESTING]

    public func window(at point: CGPoint, reading fields: WindowRecord.Fields = []) throws(WindowServerError) -> WindowRecord? {
        let struck = try withQueryConnection { queryID throws(WindowServerError) in try transport.windowAt(point, queryID) }
        return try struck.flatMap { hit throws(WindowServerError) in try window(id: hit.id, reading: fields).flatMap { record in record.receives(hit) ? record : nil } }
    }

    public func window(at point: CGPoint, below id: CGWindowID, reading fields: WindowRecord.Fields = []) throws(WindowServerError) -> WindowRecord? {
        try windows(id == kCGNullWindowID ? .onscreen : .below(id), reading: fields).first { record in record.bounds.contains(point) && record.acceptsPointerInput }
    }

    public func hit(at point: CGPoint) -> WindowHit? { try? withQueryConnection { queryID throws(WindowServerError) in try transport.windowAt(point, queryID) } }

    @MainActor public static func appKitWindowNumber(at point: CGPoint, belowWindowNumber number: Int = 0) -> Int? {
        let hit = NSWindow.windowNumber(at: point.applying(.quartzToAppKit), belowWindowWithWindowNumber: number)
        return hit > 0 ? hit : nil
    }
}

extension ServerTransport {

    // --- [ENUMERATION]

    static func windows(_ selection: WindowSelection, excludingDesktopElements: Bool, reading fields: WindowRecord.Fields, on connectionID: Int32) -> [WindowRecord]? {
        switch selection {
        case .all where !excludingDesktopElements:
            nativeWindows(reading: fields, on: connectionID).flatMap { primary in
                let ids = Array(((windowIDs(.all) ?? []) + primary.map(\.id)).uniqued())
                let missing = Set(ids).subtracting(primary.lazy.map(\.id))
                return records(ids, from: primary + (nativeWindows(Array(missing), reading: fields, on: connectionID) ?? []), reading: fields)
            } ?? publicWindows(.all, reading: fields)
        case .ids(let ids) where !excludingDesktopElements: records(Array(ids.lazy.filter { $0 != kCGNullWindowID }.uniqued()), reading: fields, on: connectionID)
        default: windowIDs(selection, excludingDesktopElements: excludingDesktopElements).flatMap { ids in records(ids, reading: fields, on: connectionID) }
        }
    }

    static func windowIDs(_ selection: WindowSelection, excludingDesktopElements: Bool = false) -> [CGWindowID]? {
        switch selection {
        case .ids(let ids): selection.isEmpty ? [] : windowIDs(.all, excludingDesktopElements: excludingDesktopElements).map { listed in Array(ids.filter(Set(listed).contains).uniqued()) }
        default:
            selection.quartz(excludingDesktopElements: excludingDesktopElements).flatMap { options, reference in cg_window_list_create(options, reference) }.map { list in
                (0..<CFArrayGetCount(list)).compactMap { index in unsafe CGWindowID(exactly: UInt(bitPattern: CFArrayGetValueAtIndex(list, index))) }
            }
        }
    }

    static func placements(of ids: [CGWindowID], on connection: Int32) -> [CGWindowID: CGRect]? {
        SLSWindowIteratorGetBounds.flatMap { bounds in query(ids, on: connection) { window, id in (id, bounds(window)) }.map { Dictionary($0) { first, _ in first } } }
    }

    static func publicWindows(_ selection: WindowSelection, reading fields: WindowRecord.Fields = []) -> [WindowRecord]? {
        let rows: CFArray? =
            switch selection {
            case .ids where selection.isEmpty: [] as CFArray
            case .ids(let ids): descriptions(of: ids.filter { $0 != kCGNullWindowID })
            default: selection.quartz().flatMap { options, reference in CGWindowListCopyWindowInfo(options, reference) }
            }
        return (rows as? [[String: Any]]).flatMap { rows in
            let records = rows.compactMap { try? WindowRecord(quartz: $0, reading: fields) }
            return records.isEmpty && !rows.isEmpty ? nil : records
        }
    }

    private static func records(_ ids: [CGWindowID], reading fields: WindowRecord.Fields, on connectionID: Int32) -> [WindowRecord]? {
        records(ids, from: nativeWindows(ids, reading: fields, on: connectionID) ?? [], reading: fields)
    }

    private static func records(_ ids: [CGWindowID], from native: [WindowRecord], reading fields: WindowRecord.Fields) -> [WindowRecord]? {
        let observed = native.keyed(by: \.id) { _, first, _ in first }
        let requiresTitle = fields.contains(.title) && (unsafe SLSWindowIteratorCopyTitle == nil)
        let copied = publicWindows(.ids(fields.contains(.metadata) || requiresTitle ? ids : ids.filter { observed[$0] == nil }), reading: fields)
        let descriptions = (copied ?? []).keyed(by: \.id) { _, first, _ in first }
        let records = ids.compactMap { id in observed[id]?.supplementing(descriptions[id], requiresTitle: requiresTitle) ?? descriptions[id] }
        return copied == nil && observed.isEmpty ? nil : records
    }

    private static func nativeWindows(_ ids: [CGWindowID]? = nil, reading fields: WindowRecord.Fields, on connectionID: Int32) -> [WindowRecord]? {
        let options: UInt64 = (fields.read(.title, 1) ?? 0) | (fields.read(.spaces, 1 << 2) ?? 0)
        let available = SLSWindowIteratorGetPID != nil && SLSWindowIteratorGetBounds != nil && SLSWindowIteratorGetLevel != nil && SLSWindowIteratorGetAttributes != nil
        return available ? query(ids, on: connectionID, options: options) { window, id in WindowRecord(window, id: id, reading: fields, on: connectionID) } : nil
    }

    private static func query<Value>(_ ids: [CGWindowID]?, on connectionID: Int32, options: UInt64 = 0, reading read: (SLSWindowIterator, CGWindowID) -> Value?) -> [Value]? {
        switch (ids, SLSWindowIteratorAdvance, SLSWindowIteratorGetWindowID) {
        case ([]?, _, _): []
        case (_, let advance?, let identify?):
            (unsafe SLSWindowQueryWindows?(connectionID, (ids ?? []) as CFArray, options)?.takeRetainedValue()).flatMap { result in unsafe SLSWindowQueryResultCopyWindows?(result)?.takeRetainedValue()
            }.map { window in sequence(state: window) { current in advance(current) ? identify(current) : nil }.compactMap { id in id == kCGNullWindowID ? nil : read(window, id) } }
        default: nil
        }
    }

    private static func descriptions(of ids: [CGWindowID]) -> CFArray? {
        var pointers = unsafe ids.map { id in unsafe UnsafeRawPointer(bitPattern: UInt(id)) }
        return pointers.withUnsafeMutableBufferPointer { buffer in unsafe CFArrayCreate(nil, buffer.baseAddress, buffer.count, nil).flatMap(CGWindowListCreateDescriptionFromArray) }
    }

    // --- [HIT_TESTING]

    static func window(at point: CGPoint, on connectionID: Int32) throws(WindowServerError) -> WindowHit? {
        let struck = unsafe hit { local, window, owner in unsafe SLSFindWindowByGeometry?(connectionID, 0, 1, 0, [point], local, window, owner) }
        func owned() -> Result<WindowHit?, WindowServerError> { unsafe hit { local, window, owner in unsafe SLSFindWindowAndOwner?(connectionID, 0, 1, 0, [point], local, window, owner) } }
        return switch struck {
        case .success(let window?): window
        case .success(nil): try? owned().get()
        case .failure(let unanswered):
            switch owned() {
            case .failure(let next) where next == WindowServerError(CGError.notImplemented): throw unanswered
            case let answer: try answer.get()
            }
        }
    }

    @unsafe private static func hit(_ find: (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<Int32>) -> CGError?) -> Result<WindowHit?, WindowServerError> {
        var (local, window, owner) = (CGPoint.zero, kCGNullWindowID, Int32.zero)
        return switch unsafe find(&local, &window, &owner) ?? .notImplemented {
        case .success: .success(window == kCGNullWindowID ? nil : WindowHit(id: window, ownerConnection: owner, localPoint: local))
        case let status: .failure(WindowServerError(status))
        }
    }
}

extension OptionSet where Element == Self { func read<Value>(_ field: Self, _ value: @autoclosure () -> Value?) -> Value? { contains(field) ? value() : nil } }

extension Sequence where Element == WindowRecord {
    func ownerProcesses(using transport: ServerTransport) -> [pid_t: Result<ProcessInstance, WindowServerError>] {
        Set(map(\.ownerPID)).keyed(by: \.self).mapValues { pid in Result { () throws(WindowServerError) in try transport.processInstance(pid) } }
    }
}

extension CGRect { fileprivate var isMeasured: Bool { !isNull && !isInfinite && origin.isFinite && size.isFinite } }
