internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
public import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
internal import OrderedCollections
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

        fileprivate init(_ window: [String: Any], isOnscreen: Bool?) {
            ownerName = window[kCGWindowOwnerName as String] as? String
            backingStore = ServerTransport.integer(window[kCGWindowStoreType as String]).flatMap(CGWindowBackingType.init(rawValue:))
            sharingState = ServerTransport.integer(window[kCGWindowSharingState as String]).flatMap(CGWindowSharingType.init(rawValue:))
            memoryUsage = ServerTransport.integer(window[kCGWindowMemoryUsage as String])
            isInVideoMemory = window[kCGWindowBackingLocationVideoMemory as String].flatMap { decodedProperty($0) }
            self.isOnscreen = isOnscreen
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
}

extension WindowRecord {
    public init(quartz window: [String: Any], reading fields: Fields = .all) throws(WindowServerError) {
        let number: Int64? = ServerTransport.integer(window[kCGWindowNumber as String])
        let id = number.flatMap { CGWindowID(exactly: $0) ?? Int32(exactly: $0).map(CGWindowID.init(bitPattern:)) }
        let bounds = (window[kCGWindowBounds as String] as? [String: Any]).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        let alpha = (window[kCGWindowAlpha as String] as? NSNumber).flatMap(Self.scalar)
        let onscreen = window[kCGWindowIsOnscreen as String].flatMap { decodedProperty($0, as: Bool.self) }
        self.init(
            id: try Self.required(kCGWindowNumber, id) { $0 != kCGNullWindowID },
            ownerPID: try Self.required(kCGWindowOwnerPID, ServerTransport.integer(window[kCGWindowOwnerPID as String])) { $0 > 0 }, bounds: try Self.required(kCGWindowBounds, bounds, \.isMeasured),
            level: try Self.required(kCGWindowLayer, ServerTransport.integer(window[kCGWindowLayer as String])), title: fields.read(.title, window[kCGWindowName as String] as? String),
            alpha: try Float(Self.required(kCGWindowAlpha, alpha, (0...1).contains)), isOrderedIn: onscreen == true)
        hasPrivateMetadata = false
        hasParentInformation = false
        metadata = fields.read(.metadata, Metadata(window, isOnscreen: onscreen))
    }

    fileprivate init?(_ window: SLSWindowIterator, id: CGWindowID, reading fields: Fields, on connection: Int32) {
        let pid = SLSWindowIteratorGetPID?(window) ?? 0
        let bounds = pid > 0 ? SLSWindowIteratorGetBounds?(window) ?? .null : .null
        let opacity = bounds.isMeasured ? SLSWindowIteratorGetAlpha?(window) ?? Self.alpha(of: id, on: connection) : nil
        switch opacity {
        case let alpha? where (0...1).contains(alpha): self.init(id: id, ownerPID: pid, bounds: bounds, alpha: alpha)
        default: return nil
        }
        let parent = SLSWindowIteratorGetParentID?(window)
        hasParentInformation = parent != nil
        parentID = parent == kCGNullWindowID ? nil : parent
        ownerConnection = SLSWindowIteratorGetOwner?(window) ?? Self.owner(of: id, on: connection)
        level = SLSWindowIteratorGetLevel?(window) ?? 0
        title = fields.read(.title, unsafe SLSWindowIteratorCopyTitle?(window)?.takeRetainedValue() as String?)
        isOrderedIn = (SLSWindowIteratorGetAttributes?(window) ?? 0) & (1 << 1) != 0
        let observed = SLSWindowIteratorGetTags?(window)
        hasPrivateMetadata = observed != nil
        tags = WindowTags(rawValue: observed ?? 0)
        switch fields.read(.cornerRadii, unsafe SLSWindowIteratorGetResolvedCornerRadii?(window)?.takeRetainedValue() as? [NSNumber]) {
        case let values? where values.count == 4:
            let radii = InlineArray<4, Double> { Self.scalar(values[$0]) ?? .nan }
            cornerRadii =
                radii.indices.allSatisfy { radii[$0].isFinite && radii[$0] >= 0 } ? BezelRadii(topLeading: radii[0], topTrailing: radii[1], bottomLeading: radii[3], bottomTrailing: radii[2]) : nil
        default: break
        }
        switch (SLSSpaceIteratorAdvance, SLSSpaceIteratorGetSpaceID) {
        case (let advance?, let identify?) where fields.contains(.spaces):
            spaceIDs = (unsafe SLSWindowIteratorCopySpaces?(window)?.takeRetainedValue()).map { spaces in
                sequence(state: spaces) { advance($0) ? identify($0) : nil }.compactMap(SpaceRecord.identifier)
            }
        default: break
        }
    }

    static func owner(of id: CGWindowID, on connection: Int32) -> Int32 {
        var owner: Int32 = 0
        return unsafe SLSGetWindowOwner?(connection, id, &owner) == .success ? owner : 0
    }

    private static func scalar(_ value: NSNumber) -> Double? { CFGetTypeID(value) == CFBooleanGetTypeID() ? nil : value.doubleValue }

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
    public var allowedLevels: ClosedRange<Int32> = CGWindowLevelForKey(.normalWindow)...CGWindowLevelForKey(.normalWindow)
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

    func agrees(with other: Self) -> Bool {
        pid == other.pid && (connection == other.connection || connection == 0 || other.connection == 0) && (process == other.process || process == nil || other.process == nil)
    }
}

extension WindowOwner { init(_ window: WindowRecord, process: ProcessInstance?) { self.init(pid: window.ownerPID, connection: window.ownerConnection, process: process) } }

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
        let wanted = spaceID == nil ? fields : fields.union(.spaces)
        return try withQueryConnection { queryID throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> in
            let rows = try records(selection, excludingDesktopElements: excludingDesktopElements, reading: wanted, on: queryID)
            switch (policy, spaceID) {
            case (nil, nil) where !wanted.contains(.spaces) || rows.allSatisfy({ $0.spaceIDs != nil }): return IdentifiedArray(rows) { first, _ in first }
            default: break
            }
            let names = policy?.excludedProcessNames ?? []
            var excluded: OrderedDictionary<pid_t, Bool> = [:]
            let eligible = rows.lazy.uniqued(on: \.id).filter { policy?.matches($0) != false }
            let present = eligible.compactMap { [self] row -> WindowRecord? in
                let record = placed(row, reading: wanted, on: queryID)
                switch spaceID {
                case let space? where record.spaceIDs?.contains(space) != true: return nil
                default:
                    let pid = row.ownerPID
                    let hidden = !names.isEmpty && excluded.updateValue(forKey: pid, default: transport.processDisplayName(pid, queryID).map(names.contains) == true) { $0 }
                    return hidden ? nil : record
                }
            }
            return IdentifiedArray(uniqueElements: present)
        }
    }

    public func window(id: CGWindowID, reading fields: WindowRecord.Fields = .standard) throws(WindowServerError) -> WindowRecord? {
        try withQueryConnection { queryID throws(WindowServerError) in try records(.ids([id]), reading: fields, on: queryID).first { $0.id == id }.map { placed($0, reading: fields, on: queryID) } }
    }

    private func records(_ selection: WindowSelection, excludingDesktopElements: Bool = false, reading fields: WindowRecord.Fields, on queryID: Int32) throws(WindowServerError) -> [WindowRecord] {
        try WindowServerError.require(selection.isEmpty ? [] : transport.windows(queryID, selection, excludingDesktopElements, fields), or: .unanswered)
    }

    private func placed(_ row: WindowRecord, reading fields: WindowRecord.Fields, on queryID: Int32) -> WindowRecord {
        var record = row
        record.spaceIDs = row.spaceIDs ?? fields.read(.spaces, transport.windowSpaces(queryID, row.id, .all))
        return record
    }

    public func placements(of windows: [CGWindowID]) throws(WindowServerError) -> [CGWindowID: CGRect] {
        let ids = Array(windows.lazy.filter { $0 != kCGNullWindowID }.uniqued())
        return try withQueryConnection { connection throws(WindowServerError) in
            let frames =
                ids.isEmpty
                ? [:]
                : transport.placements(ids, connection)
                    ?? transport.windows(connection, .ids(ids), false, []).map { records in Dictionary(records.lazy.map { ($0.id, $0.bounds) }) { first, _ in first } }
            return try WindowServerError.require(frames, or: .unanswered)
        }
    }

    // --- [HIT_TESTING]

    public func window(at point: CGPoint, reading fields: WindowRecord.Fields = []) throws(WindowServerError) -> WindowRecord? {
        try withQueryConnection { queryID throws(WindowServerError) in
            try transport.windowAt(point, queryID).flatMap { hit throws(WindowServerError) in
                let row = try records(.ids([hit.id]), reading: fields, on: queryID).first { $0.id == hit.id }
                return row.flatMap { record in
                    hit.ownerConnection != 0 && hit.ownerConnection == record.ownerConnection && record.acceptsPointerInput ? placed(record, reading: fields, on: queryID) : nil
                }
            }
        }
    }

    public func window(at point: CGPoint, below id: CGWindowID, reading fields: WindowRecord.Fields = []) throws(WindowServerError) -> WindowRecord? {
        try withQueryConnection { queryID throws(WindowServerError) in
            let rows = try records(id == kCGNullWindowID ? .onscreen : .below(id), reading: fields, on: queryID)
            return rows.lazy.uniqued(on: \.id).first { $0.bounds.contains(point) && $0.acceptsPointerInput }.map { placed($0, reading: fields, on: queryID) }
        }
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
        let requiresTitle = fields.contains(.title) && (unsafe SLSWindowIteratorCopyTitle == nil)
        let supplement = fields.contains(.metadata) || requiresTitle
        let options: UInt64 = (fields.read(.title, 1) ?? 0) | (fields.read(.spaces, 1 << 2) ?? 0)
        let available = SLSWindowIteratorGetPID != nil && SLSWindowIteratorGetBounds != nil && SLSWindowIteratorGetLevel != nil && SLSWindowIteratorGetAttributes != nil
        func native(_ ids: [CGWindowID]) -> [WindowRecord]? {
            let target = ids.count == 1 ? ids.first : nil
            return available
                ? query(
                    ids, on: connectionID, options: options,
                    reading: { cursor, id -> WindowRecord? in target == nil || target == id ? WindowRecord(cursor, id: id, reading: fields, on: connectionID) : nil },
                    collecting: { rows in target == nil ? Array(rows.compacted()) : Array(rows.compacted().prefix(1)) }) : nil
        }
        func merged(_ native: WindowRecord?, _ description: WindowRecord?) -> WindowRecord? {
            switch (native, description) {
            case (var record?, let details?) where record.ownerPID == details.ownerPID:
                record.metadata = details.metadata
                record.title = requiresTitle ? details.title : record.title
                return record
            default: return native ?? description
            }
        }
        func records(_ listed: [CGWindowID], supplementing primary: [WindowRecord]? = nil) -> [WindowRecord]? {
            let rows = primary ?? (listed.isEmpty ? [] : native(listed) ?? [])
            switch listed.count {
            case rows.count where !supplement && listed.elementsEqual(rows.lazy.map(\.id)): return rows
            case 1 where primary == nil:
                let descriptions = publicWindows(.ids(listed), reading: fields)
                let record = merged(rows.first, descriptions?.first { $0.id == listed.first })
                return record.map { [$0] } ?? (descriptions == nil ? nil : [])
            default: break
            }
            let ids = primary == nil ? listed : OrderedSet(listed).union(rows.lazy.map(\.id)).elements
            var observed = rows.keyed(by: \.id) { _, first, _ in first }
            let missing = rows.isEmpty ? ids : ids.filter { observed[$0] == nil }
            let additional = primary == nil || missing.isEmpty ? [] : native(missing) ?? []
            observed.merge(additional.lazy.map { ($0.id, $0) }) { first, _ in first }
            let requested = supplement ? ids : additional.isEmpty ? missing : missing.filter { observed[$0] == nil }
            let descriptions = publicWindows(.ids(requested), reading: fields)?.keyed(by: \.id) { _, first, _ in first }
            return descriptions == nil && observed.isEmpty ? nil : ids.compactMap { merged(observed[$0], descriptions?[$0]) }
        }

        switch selection {
        case .all where !excludingDesktopElements: return native([]).flatMap { records(windowIDs(.all) ?? [], supplementing: $0) } ?? publicWindows(.all, reading: fields)
        case .ids(let ids) where !excludingDesktopElements: return records(ids.count == 1 && ids.first != kCGNullWindowID ? ids : Array(ids.lazy.filter { $0 != kCGNullWindowID }.uniqued()))
        default: return windowIDs(selection, excludingDesktopElements: excludingDesktopElements).flatMap { records($0) }
        }
    }

    static func windowIDs(_ selection: WindowSelection, excludingDesktopElements: Bool = false) -> [CGWindowID]? {
        switch selection {
        case .ids(let ids): selection.isEmpty ? [] : windowIDs(.all, excludingDesktopElements: excludingDesktopElements).map { OrderedSet(ids).intersection($0).elements }
        default:
            selection.quartz(excludingDesktopElements: excludingDesktopElements).flatMap { options, reference in cg_window_list_create(options, reference) }.map { list in
                (0..<CFArrayGetCount(list)).compactMap { index in unsafe CGWindowID(exactly: UInt(bitPattern: CFArrayGetValueAtIndex(list, index))) }
            }
        }
    }

    static func placements(of ids: [CGWindowID], on connection: Int32) -> [CGWindowID: CGRect]? {
        SLSWindowIteratorGetBounds.flatMap { bounds in
            ids.isEmpty ? [:] : query(ids, on: connection, reading: { window, id in (id, bounds(window)) }, collecting: { rows in Dictionary(rows.compacted()) { first, _ in first } })
        }
    }

    static func publicWindows(_ selection: WindowSelection, reading fields: WindowRecord.Fields = []) -> [WindowRecord]? {
        let rows: CFArray?
        switch selection {
        case .ids where selection.isEmpty: return []
        case .ids(let ids):
            rows = withUnsafeTemporaryAllocation(of: UnsafeRawPointer?.self, capacity: ids.count) { buffer in
                let pointers = unsafe ids.lazy.filter { $0 != kCGNullWindowID }.map { id in unsafe UnsafeRawPointer(bitPattern: UInt(id)) }
                let count = unsafe buffer.initialize(from: pointers).index
                return unsafe CFArrayCreate(nil, buffer.baseAddress, count, nil).flatMap(CGWindowListCreateDescriptionFromArray)
            }
        default: rows = selection.quartz().flatMap { options, reference in CGWindowListCopyWindowInfo(options, reference) }
        }
        return (rows as? [[String: Any]]).flatMap { rows in
            let records = rows.compactMap { try? WindowRecord(quartz: $0, reading: fields) }
            return records.isEmpty && !rows.isEmpty ? nil : records
        }
    }

    private static func query<Row, Value>(
        _ ids: [CGWindowID], on connectionID: Int32, options: UInt64 = 0, reading read: (SLSWindowIterator, CGWindowID) -> Row?, collecting collect: (UnfoldSequence<Row?, SLSWindowIterator>) -> Value
    ) -> Value? {
        switch (SLSWindowIteratorAdvance, SLSWindowIteratorGetWindowID) {
        case (let advance?, let identify?):
            let result = unsafe SLSWindowQueryWindows?(connectionID, ids as CFArray, options)?.takeRetainedValue()
            defer { extendLifetime(result) }
            return result.flatMap { unsafe SLSWindowQueryResultCopyWindows?($0)?.takeRetainedValue() }.map { window in
                withoutActuallyEscaping(read) { read in
                    let rows = sequence(state: window) { current -> Row?? in
                        let id = advance(current) ? identify(current) : nil
                        return id.map { $0 == kCGNullWindowID ? nil : read(current, $0) }
                    }
                    return collect(rows)
                }
            }
        default: return nil
        }
    }

    // --- [HIT_TESTING]

    static func window(at point: CGPoint, on connectionID: Int32) throws(WindowServerError) -> WindowHit? {
        let struck = unsafe hit(at: point) { screen, local, window, owner in unsafe SLSFindWindowByGeometry?(connectionID, 0, 1, 0, screen, local, window, owner) }
        func owned() -> Result<WindowHit?, WindowServerError> {
            unsafe hit(at: point) { screen, local, window, owner in unsafe SLSFindWindowAndOwner?(connectionID, 0, 1, 0, screen, local, window, owner) }
        }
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

    @unsafe private static func hit(
        at point: CGPoint, _ find: (UnsafePointer<CGPoint>, UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<Int32>) -> CGError?
    ) -> Result<WindowHit?, WindowServerError> {
        var (local, window, owner) = (CGPoint.zero, kCGNullWindowID, Int32.zero)
        let status = withUnsafePointer(to: point) { screen in unsafe find(screen, &local, &window, &owner) }
        return switch status ?? .notImplemented {
        case .success: .success(window == kCGNullWindowID ? nil : WindowHit(id: window, ownerConnection: owner, localPoint: local))
        case let status: .failure(WindowServerError(status))
        }
    }
}

extension OptionSet where Element == Self { func read<Value>(_ field: Self, _ value: @autoclosure () -> Value?) -> Value? { contains(field) ? value() : nil } }

extension Sequence where Element == WindowRecord {
    func ownerProcesses(using transport: ServerTransport) -> [pid_t: Result<ProcessInstance, WindowServerError>] {
        Dictionary(uniqueKeysWithValues: lazy.map(\.ownerPID).uniqued().map { pid in (pid, Result { () throws(WindowServerError) in try transport.processInstance(pid) }) })
    }
}

extension CGRect { fileprivate var isMeasured: Bool { !isNull && !isInfinite && origin.isFinite && size.isFinite } }
