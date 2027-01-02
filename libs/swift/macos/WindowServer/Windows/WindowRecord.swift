internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
public import IdentifiedCollections
public import MacOSSPI
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowSelection: Equatable, Sendable {
    case all
    case onscreen
    case ids([CGWindowID])
    case above(CGWindowID, includingReference: Bool = false)
    case below(CGWindowID, includingReference: Bool = false)

    fileprivate var query: (ids: [CGWindowID]?, options: CGWindowListOption, reference: CGWindowID) {
        switch self {
        case .all: (nil, .optionAll, kCGNullWindowID)
        case .onscreen: (nil, .optionOnScreenOnly, kCGNullWindowID)
        case .ids(let ids): (Array(ids.lazy.filter { $0 != kCGNullWindowID }.uniqued()), .optionAll, kCGNullWindowID)
        case .above(let reference, let isIncluded): (nil, [.optionOnScreenAboveWindow, isIncluded ? .optionIncludingWindow : []], reference)
        case .below(let reference, let isIncluded): (nil, [.optionOnScreenBelowWindow, isIncluded ? .optionIncludingWindow : []], reference)
        }
    }
}

extension WindowTags: @retroactive Codable, @retroactive Hashable {}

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

        var queryOptions: SLSWindowQueryFlags { (read(.title, SLSWindowQueryFlags.title) ?? []).union(read(.spaces, .spaces) ?? []) }
    }

    public let id: CGWindowID
    public let ownerPID: pid_t
    public let bounds: CGRect
    @Init(.public) public internal(set) var parentID: CGWindowID? = nil
    @Init(.public) public internal(set) var ownerConnection: Int32 = 0
    @Init(.public) public internal(set) var level: CGWindowLevel = 0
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
        let alpha = window[kCGWindowAlpha as String].flatMap { decodedProperty($0, as: Double.self) }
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

    fileprivate init?(_ window: SLSWindowIterator, id: CGWindowID, reading fields: Fields) {
        let (pid, bounds, alpha) = (window.pid, window.bounds, window.alpha)
        switch alpha {
        case 0...1 where pid > 0 && bounds.isMeasured: self.init(id: id, ownerPID: pid, bounds: bounds, alpha: alpha)
        default: return nil
        }
        (hasParentInformation, hasPrivateMetadata) = (true, true)
        parentID = window.parentID == kCGNullWindowID ? nil : window.parentID
        ownerConnection = window.owner.rawValue
        level = window.level
        title = fields.read(.title, window.copyTitle() as String?)
        isOrderedIn = window.attributes.contains(.orderedIn)
        tags = window.tags
        cornerRadii = fields.read(.cornerRadii, window.getResolvedCornerRadii() as? [NSNumber]).flatMap { (values: [NSNumber]) -> BezelRadii? in
            let corners = values.compactMap { decodedProperty($0, as: Double.self) }.filter { $0 >= 0 }.map { CGSize(width: $0, height: $0) }
            return values.count == 4 && corners.count == values.count ? BezelRadii(topLeft: corners[0], topRight: corners[1], bottomLeft: corners[3], bottomRight: corners[2]) : nil
        }
        spaceIDs = fields.read(.spaces, window.copySpaces()).map { spaces in sequence(state: spaces) { $0.advance() ? $0.spaceID : nil }.compactMap(SpaceRecord.identifier) }
    }

    static func owner(of id: CGWindowID, on connection: Int32) -> Int32 {
        var owner = SLSConnectionID(0)
        return unsafe SLSConnectionID(connection).getWindowOwner(id, &owner) == .success ? owner.rawValue : 0
    }

    private static func required<Value>(_ key: CFString, _ value: Value?, _ accepts: (Value) -> Bool = { _ in true }) throws(WindowServerError) -> Value {
        try WindowServerError.require(value.flatMap { accepts($0) ? $0 : nil }, or: .invalidValue(.text(key as String)))
    }
}

@MemberwiseInit(.public) public struct WindowFilterPolicy: Codable, Equatable, Sendable {
    public static let standard = Self()

    public var minSize: CGSize = .zero
    public var allowedLevels: [ClosedRange<CGWindowLevel>] = [CGWindowLevelForKey(.normalWindow)...CGWindowLevelForKey(.normalWindow)]
    public var excludedPIDs: Set<pid_t> = []
    public var excludedProcessNames: Set<String> = []
    public var excludedBundleIdentifiers: Set<String> = []
    public var excludedTags: WindowTags = [.minimized]
    public var anyOfTags: WindowTags = []
    public var excludeChildren: Bool = false
    public var minimumAlpha: Float = .zero

    public func matches(_ record: WindowRecord, processName: String? = nil, bundleIdentifier: String? = nil) -> Bool {
        bundleIdentifier.map(excludedBundleIdentifiers.contains) != true && allowedLevels.contains { $0.contains(record.level) } && !excludedPIDs.contains(record.ownerPID)
            && processName.map(excludedProcessNames.contains) != true && record.alpha >= minimumAlpha && record.bounds.width >= minSize.width && record.bounds.height >= minSize.height
            && (record.hasPrivateMetadata || excludedTags.isEmpty && anyOfTags.isEmpty) && record.tags.isDisjoint(with: excludedTags) && (anyOfTags.isEmpty || !record.tags.isDisjoint(with: anyOfTags))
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
        _ selection: WindowSelection = .all, excludingDesktopElements: Bool = false, matching policy: WindowFilterPolicy? = nil, in spaces: Set<SpaceRecord.ID>? = nil,
        reading fields: WindowRecord.Fields = .standard
    ) throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> {
        let wanted = spaces == nil ? fields : fields.union(.spaces)
        return try withQueryConnection { queryID throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> in
            let rows = try records(selection, excludingDesktopElements: excludingDesktopElements, reading: wanted, on: queryID)
            let names = policy?.excludedProcessNames ?? []
            let bundles = policy?.excludedBundleIdentifiers ?? []
            var excluded: OrderedDictionary<pid_t, Bool> = [:]
            let eligible = rows.lazy.uniqued(on: \.id).filter { policy?.matches($0) != false }
            let present = eligible.map { [self] row in placed(row, reading: wanted, on: queryID) }.filter { record in spaces?.isDisjoint(with: record.spaceIDs ?? []) != true }.filter {
                [self] record in
                let pid = record.ownerPID
                let hidden = excluded.updateValue(
                    forKey: pid,
                    default: !names.isEmpty && transport.processDisplayName(pid, queryID).map(names.contains) == true
                        || !bundles.isEmpty && NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map(bundles.contains) == true
                ) { $0 }
                return !hidden
            }
            return IdentifiedArray(uniqueElements: present)
        }
    }

    public func window(id: CGWindowID, reading fields: WindowRecord.Fields = .standard) throws(WindowServerError) -> WindowRecord? {
        try withQueryConnection { queryID throws(WindowServerError) in try records(.ids([id]), reading: fields, on: queryID).first { $0.id == id }.map { placed($0, reading: fields, on: queryID) } }
    }

    private func records(_ selection: WindowSelection, excludingDesktopElements: Bool = false, reading fields: WindowRecord.Fields, on queryID: Int32) throws(WindowServerError) -> [WindowRecord] {
        try WindowServerError.require(selection.query.ids?.isEmpty == true ? [] : transport.windows(queryID, selection, excludingDesktopElements, fields), or: .unanswered)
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

    public func window(at point: CGPoint, below id: CGWindowID? = nil, reading fields: WindowRecord.Fields = []) throws(WindowServerError) -> WindowRecord? {
        try withQueryConnection { queryID throws(WindowServerError) in
            switch id {
            case nil:
                return try transport.windowAt(point, queryID).flatMap { hit throws(WindowServerError) in
                    let row = try records(.ids([hit.id]), reading: fields, on: queryID).first { $0.id == hit.id }
                    return row.flatMap { record in
                        hit.ownerConnection != 0 && hit.ownerConnection == record.ownerConnection && record.acceptsPointerInput ? placed(record, reading: fields, on: queryID) : nil
                    }
                }
            case let id?:
                let rows = try records(id == kCGNullWindowID ? .onscreen : .below(id), reading: fields, on: queryID)
                return rows.lazy.uniqued(on: \.id).first { $0.bounds.contains(point) && $0.acceptsPointerInput }.map { placed($0, reading: fields, on: queryID) }
            }
        }
    }

    public func hit(at point: CGPoint) throws(WindowServerError) -> WindowHit? { try withQueryConnection { queryID throws(WindowServerError) in try transport.windowAt(point, queryID) } }

    @MainActor public static func appKitWindowNumber(at point: CGPoint, belowWindowNumber number: Int = 0) -> Int? {
        let hit = NSWindow.windowNumber(at: point.applying(.verticalFlip(height: Display.ID.main.bounds.height)), belowWindowWithWindowNumber: number)
        return hit > 0 ? hit : nil
    }
}

extension ServerTransport {
    // --- [ENUMERATION]

    static func windows(_ selection: WindowSelection, excludingDesktopElements: Bool, reading fields: WindowRecord.Fields, on connectionID: Int32) -> [WindowRecord]? {
        let supplement = fields.contains(.metadata)
        func native(_ ids: [CGWindowID]) -> [WindowRecord]? {
            let target = ids.count == 1 ? ids.first : nil
            return query(
                ids, on: connectionID, options: fields.queryOptions, reading: { cursor, id -> WindowRecord? in target == nil || target == id ? WindowRecord(cursor, id: id, reading: fields) : nil },
                collecting: { rows in target == nil ? Array(rows.compacted()) : Array(rows.compacted().prefix(1)) })
        }
        func merged(_ native: WindowRecord?, _ description: WindowRecord?) -> WindowRecord? {
            switch (native, description) {
            case (var record?, let details?) where record.ownerPID == details.ownerPID:
                record.metadata = details.metadata
                return record
            default: return native ?? description
            }
        }
        func records(_ listed: [CGWindowID], supplementing primary: [WindowRecord]? = nil) -> [WindowRecord]? {
            let rows = primary ?? (listed.isEmpty ? [] : native(listed) ?? [])
            return !supplement && listed.elementsEqual(rows.lazy.map(\.id)) ? rows : completed(rows, listed: listed, supplementing: primary)
        }
        func completed(_ rows: [WindowRecord], listed: [CGWindowID], supplementing primary: [WindowRecord]?) -> [WindowRecord]? {
            let ids = primary == nil ? listed : OrderedSet(listed).union(rows.lazy.map(\.id)).elements
            var observed = rows.keyed(by: \.id) { _, first, _ in first }
            let missing = rows.isEmpty ? ids : ids.filter { observed[$0] == nil }
            let additional = primary == nil || missing.isEmpty ? [] : native(missing) ?? []
            observed.merge(additional.lazy.map { ($0.id, $0) }) { first, _ in first }
            let requested = supplement ? ids : additional.isEmpty ? missing : missing.filter { observed[$0] == nil }
            let descriptions = publicWindows(.ids(requested), reading: fields)?.keyed(by: \.id) { _, first, _ in first }
            return descriptions == nil && observed.isEmpty ? nil : ids.compactMap { merged(observed[$0], descriptions?[$0]) }
        }

        switch (selection, selection.query.ids) {
        case (.all, _) where !excludingDesktopElements: return native([]).flatMap { records(windowIDs(.all) ?? [], supplementing: $0) } ?? publicWindows(.all, reading: fields)
        case (_, let ids?) where !excludingDesktopElements: return records(ids)
        case _: return windowIDs(selection, excludingDesktopElements: excludingDesktopElements).flatMap { records($0) }
        }
    }

    static func windowIDs(_ selection: WindowSelection, excludingDesktopElements: Bool = false) -> [CGWindowID]? {
        let (ids, options, reference) = selection.query
        let listed = ids?.isEmpty == true ? [] : CGWindowListIdentifiers(options.union(excludingDesktopElements ? .excludeDesktopElements : []), reference)?.map(\.uint32Value)
        return listed.map { listed in ids.map { ids in OrderedSet(ids).intersection(listed).elements } ?? listed }
    }

    static func placements(of ids: [CGWindowID], on connection: Int32) -> [CGWindowID: CGRect]? {
        ids.isEmpty ? [:] : query(ids, on: connection, reading: { window, id in (id, window.bounds) }, collecting: { rows in Dictionary(rows.compacted()) { first, _ in first } })
    }

    static func publicWindows(_ selection: WindowSelection, reading fields: WindowRecord.Fields = []) -> [WindowRecord]? {
        let (ids, options, reference) = selection.query
        let rows = ids.map { ids in ids.isEmpty ? [] as CFArray : CGWindowListCreateDescription(of: ids.span) } ?? CGWindowListCopyWindowInfo(options, reference)
        return (rows as? [[String: Any]]).flatMap { rows in
            let records = rows.compactMap { try? WindowRecord(quartz: $0, reading: fields) }
            return records.isEmpty && !rows.isEmpty ? nil : records
        }
    }

    private static func query<Row, Value>(
        _ ids: [CGWindowID], on connectionID: Int32, options: SLSWindowQueryFlags = [], reading read: (SLSWindowIterator, CGWindowID) -> Row?,
        collecting collect: (UnfoldSequence<Row?, SLSWindowIterator>) -> Value
    ) -> Value? {
        let result = SLSConnectionID(connectionID).queryWindows(ids as CFArray, options: options)
        defer { extendLifetime(result) }
        return result?.copyWindows().map { window in
            withoutActuallyEscaping(read) { read in
                let rows = sequence(state: window) { current -> Row?? in
                    let id = current.advance() ? current.windowID : nil
                    return id.map { $0 == kCGNullWindowID ? nil : read(current, $0) }
                }
                return collect(rows)
            }
        }
    }

    // --- [HIT_TESTING]

    static func window(at point: CGPoint, on connectionID: Int32) throws(WindowServerError) -> WindowHit? {
        var (location, window, owner) = (CGPoint.zero, kCGNullWindowID, SLSConnectionID(0))
        let order = Int32(NSWindow.OrderingMode.above.rawValue)
        try WindowServerError.check(
            unsafe SLSConnectionID(connectionID).findWindow(relativeTo: kCGNullWindowID, order: order, other: 0, at: point, location: &location, window: &window, owner: &owner))
        return window == kCGNullWindowID ? nil : WindowHit(id: window, ownerConnection: owner.rawValue, localPoint: location)
    }
}

extension OptionSet where Element == Self { func read<Value>(_ field: Self, _ value: @autoclosure () -> Value?) -> Value? { contains(field) ? value() : nil } }

extension Sequence where Element == WindowRecord {
    func ownerProcesses(using transport: ServerTransport) -> [pid_t: Result<ProcessInstance, WindowServerError>] {
        Dictionary(uniqueKeysWithValues: lazy.map(\.ownerPID).uniqued().map { pid in (pid, Result { () throws(WindowServerError) in try transport.processInstance(pid) }) })
    }
}

extension CGRect { fileprivate var isMeasured: Bool { !isNull && !isInfinite && origin.isFinite && size.isFinite } }
