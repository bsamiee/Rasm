@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Foundation
internal import PrivateSPI
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowQueryOptions: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let spaces = Self(rawValue: 1 << 2)
    public static let managedDisplays = Self(rawValue: 1 << 3)
}

public struct WindowSnapshotFields: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let cornerRadii = Self(rawValue: 1 << 0)
    public static let title = Self(rawValue: 1 << 1)
    public static let standard: Self = [.cornerRadii, .title]
}

public struct SpaceAttributes: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let orderedIn = Self(rawValue: 1 << 0)
}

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

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowRecord: Equatable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let id: CGWindowID
    public let parentID: CGWindowID?
    public let ownerPID: pid_t
    public let ownerConnection: Int32
    public let level: Int32
    public let bounds: CGRect
    public let title: String?
    public let alpha: Float
    public let attributes: UInt32
    public let tags: WindowTags
    public let cornerRadii: BezelRadii?
    public let spaceIDs: [UInt64]
    public let ownerName: String?

    // --- [INITIALIZATION]

    public init(
        id: CGWindowID, ownerPID: pid_t, bounds: CGRect, parentID: CGWindowID? = nil, ownerConnection: Int32 = 0, level: Int32 = 0, title: String? = nil, alpha: Float = 1, attributes: UInt32 = 0,
        tags: WindowTags = [], cornerRadii: BezelRadii? = nil, spaceIDs: [UInt64] = [], ownerName: String? = nil
    ) {
        self.id = id
        self.parentID = parentID
        self.ownerPID = ownerPID
        self.ownerConnection = ownerConnection
        self.level = level
        self.bounds = bounds
        self.title = title
        self.alpha = alpha
        self.attributes = attributes
        self.tags = tags
        self.cornerRadii = cornerRadii
        self.spaceIDs = spaceIDs
        self.ownerName = ownerName
    }

    // --- [PREDICATES]

    public var isOrderedIn: Bool { attributes & (1 << 1) != 0 }
    public var isMinimized: Bool { tags.contains(.minimized) }
    public var isFloating: Bool { tags.contains(.floating) }
    public var isModal: Bool { tags.contains(.modal) }
    public var isSticky: Bool { tags.contains(.sticky) }
    public var isDocument: Bool { tags.contains(.document) }
    public var isFullscreen: Bool { tags.contains(.fullscreen) }

    public var resolvedCornerRadii: BezelRadii {
        cornerRadii
            ?? BezelRadii(
                topLeading: BezelRadii.standardWindowCorner, topTrailing: BezelRadii.standardWindowCorner, bottomLeading: BezelRadii.standardWindowCorner,
                bottomTrailing: BezelRadii.standardWindowCorner)
    }
}

extension BezelRadii { public static let standardWindowCorner: CGFloat = 16 }

public struct SpaceRecord: Equatable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let id: UInt64
    public let rawType: UInt32
    public let attributes: SpaceAttributes

    // --- [INITIALIZATION]

    public init(id: UInt64, rawType: UInt32 = 0, attributes: SpaceAttributes = []) {
        self.id = id
        self.rawType = rawType
        self.attributes = attributes
    }

    // --- [PREDICATES]

    public var isManaged: Bool { rawType == 0 }
    public var isFullscreen: Bool { rawType == 4 }
    public var isOrderedIn: Bool { attributes.contains(.orderedIn) }
}

public struct ManagedDisplayRecord: Equatable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let displayUUID: UUID
    public let spaces: [SpaceRecord]

    // --- [INITIALIZATION]

    public init(displayUUID: UUID, spaces: [SpaceRecord]) {
        self.displayUUID = displayUUID
        self.spaces = spaces
    }

    // --- [PROJECTIONS]

    public var currentSpaceID: UInt64? { spaces.first(where: \.isOrderedIn)?.id ?? spaces.first?.id }
}

public struct WindowFilterPolicy: Equatable, Sendable {
    // --- [PROPERTIES]

    public let minSize: CGSize
    public let allowedLevels: ClosedRange<Int32>
    public let excludedPIDs: Set<pid_t>
    public let excludedProcessNames: Set<String>
    public let excludeSticky: Bool
    public let excludeChildren: Bool
    public let requireDocumentOrFloating: Bool
    public let includeMinimized: Bool
    public let minimumAlpha: Float

    // --- [CONSTANTS]

    public static let standard = Self(
        minSize: CGSize(width: 48, height: 48), allowedLevels: 0...0, excludedPIDs: [], excludedProcessNames: [], excludeSticky: false, excludeChildren: false, requireDocumentOrFloating: false,
        includeMinimized: false, minimumAlpha: 0.01)

    public static let strict = Self(
        minSize: CGSize(width: 48, height: 48), allowedLevels: Int32(CGWindowLevelForKey(.normalWindow))...Int32(CGWindowLevelForKey(.mainMenuWindow) - 1), excludedPIDs: [],
        excludedProcessNames: ["PIPAgent", "NotificationCenter", "notificationcenterui"], excludeSticky: false, excludeChildren: true, requireDocumentOrFloating: true, includeMinimized: false,
        minimumAlpha: 0.01)

    // --- [INITIALIZATION]

    public init(
        minSize: CGSize = CGSize(width: 48, height: 48), allowedLevels: ClosedRange<Int32> = 0...0, excludedPIDs: Set<pid_t> = [], excludedProcessNames: Set<String> = [], excludeSticky: Bool = false,
        excludeChildren: Bool = false, requireDocumentOrFloating: Bool = false, includeMinimized: Bool = false, minimumAlpha: Float = 0.01
    ) {
        self.minSize = minSize
        self.allowedLevels = allowedLevels
        self.excludedPIDs = excludedPIDs
        self.excludedProcessNames = excludedProcessNames
        self.excludeSticky = excludeSticky
        self.excludeChildren = excludeChildren
        self.requireDocumentOrFloating = requireDocumentOrFloating
        self.includeMinimized = includeMinimized
        self.minimumAlpha = minimumAlpha
    }

    // --- [PREDICATES]

    public func matches(_ record: WindowRecord, processName: String? = nil) -> Bool {
        let excludedByName = !excludedProcessNames.isEmpty && (processName ?? record.ownerName).map(excludedProcessNames.contains) == true
        return allowedLevels.contains(record.level) && !excludedPIDs.contains(record.ownerPID) && !excludedByName && record.alpha >= minimumAlpha && record.bounds.width >= minSize.width
            && record.bounds.height >= minSize.height && (!excludeSticky || !record.isSticky) && (!excludeChildren || record.parentID == nil)
            && (!requireDocumentOrFloating || record.isDocument || record.isFloating) && (includeMinimized || !record.isMinimized)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct WindowCatalogSource: Sendable {
    package var windowsByID: @Sendable (Int32, [CGWindowID], WindowQueryOptions, WindowSnapshotFields) -> [WindowRecord]
    package var managedDisplays: @Sendable (Int32) -> [ManagedDisplayRecord]
    package var windowUnderPoint: @Sendable (CGPoint, Int32) -> (windowID: CGWindowID, ownerConnection: Int32, localPoint: CGPoint)?
    package var geometryWindowAtPoint: @Sendable (CGPoint, Int32) -> (windowID: CGWindowID, ownerConnection: Int32, localPoint: CGPoint)?
    package var windowSpaces: @Sendable (Int32, CGWindowID, UInt32) -> [UInt64]

    package init(
        windowsByID: @escaping @Sendable (Int32, [CGWindowID], WindowQueryOptions, WindowSnapshotFields) -> [WindowRecord] = { _, _, _, _ in [] },
        managedDisplays: @escaping @Sendable (Int32) -> [ManagedDisplayRecord] = { _ in [] },
        windowUnderPoint: @escaping @Sendable (CGPoint, Int32) -> (windowID: CGWindowID, ownerConnection: Int32, localPoint: CGPoint)? = { _, _ in nil },
        geometryWindowAtPoint: @escaping @Sendable (CGPoint, Int32) -> (windowID: CGWindowID, ownerConnection: Int32, localPoint: CGPoint)? = { _, _ in nil },
        windowSpaces: @escaping @Sendable (Int32, CGWindowID, UInt32) -> [UInt64] = { _, _, _ in [] }
    ) {
        self.windowsByID = windowsByID
        self.managedDisplays = managedDisplays
        self.windowUnderPoint = windowUnderPoint
        self.geometryWindowAtPoint = geometryWindowAtPoint
        self.windowSpaces = windowSpaces
    }
}

public final class WindowCatalog: Sendable {
    private let connection: ServerConnection
    private let source: WindowCatalogSource?

    public init(connection: ServerConnection) {
        self.connection = connection
        self.source = nil
    }

    package init(connection: ServerConnection, source: WindowCatalogSource) {
        self.connection = connection
        self.source = source
    }

    public func allWindows(options: WindowQueryOptions = [.spaces], fields: WindowSnapshotFields? = nil) -> [WindowRecord] {
        let resolvedFields = fields ?? (options.isEmpty ? [] : .standard)
        return connection.withQueryConnection { queryID in
            source?.windowsByID(queryID, [], options, resolvedFields) ?? Self.queryWindows(connectionID: queryID, windowIDs: [], options: options, fields: resolvedFields)
        }
    }

    public func windows(matching policy: WindowFilterPolicy = .standard) -> [WindowRecord] { matching(allWindows(options: [.spaces]), policy: policy) }

    public func windows(on spaceID: UInt64, matching policy: WindowFilterPolicy = .standard) -> [WindowRecord] {
        matching(allWindows(options: [.spaces]).filter { record in record.spaceIDs.contains(spaceID) }, policy: policy)
    }

    private func matching(_ records: [WindowRecord], policy: WindowFilterPolicy) -> [WindowRecord] {
        guard !policy.excludedProcessNames.isEmpty else { return records.filter { policy.matches($0) } }
        let names = Dictionary(records.compactMap { record in record.ownerName.map { (record.ownerPID, $0) } }, uniquingKeysWith: { first, _ in first })
        let missing = Set(records.map(\.ownerPID)).subtracting(names.keys)
        let resolvedNames = names.merging(
            Dictionary(uniqueKeysWithValues: missing.compactMap { pid in connection.processDisplayName(of: pid).map { (pid, $0) } }), uniquingKeysWith: { first, _ in first })
        return records.filter { record in policy.matches(record, processName: record.ownerName ?? resolvedNames[record.ownerPID]) }
    }

    public func window(id: CGWindowID, options: WindowQueryOptions = [.spaces], fields: WindowSnapshotFields = .standard) -> WindowRecord? {
        guard id != kCGNullWindowID else { return nil }
        return connection.withQueryConnection { queryID in
            let records = source?.windowsByID(queryID, [id], options, fields) ?? Self.queryWindows(connectionID: queryID, windowIDs: [id], options: options, fields: fields)
            return records.first { record in record.id == id }
        }
    }

    public func frontmostWindow(excludingWindowID: CGWindowID? = nil, matching policy: WindowFilterPolicy = .standard) -> WindowRecord? {
        windows(matching: policy).first { record in record.id != excludingWindowID }
    }

    public func window(at point: CGPoint, excludingWindowID: CGWindowID? = nil) -> WindowRecord? {
        let hit = connection.withQueryConnection { queryID in
            source.map { source in source.geometryWindowAtPoint(point, queryID) ?? source.windowUnderPoint(point, queryID) } ?? Self.findWindow(at: point, connectionID: queryID)
        }
        return hit.flatMap { hit in hit.windowID == excludingWindowID ? nil : window(id: hit.windowID) }
            ?? allWindows(options: [.spaces]).first { record in record.id != excludingWindowID && record.bounds.contains(point) }
    }

    public func managedDisplays() -> [ManagedDisplayRecord] { connection.withQueryConnection { queryID in source?.managedDisplays(queryID) ?? Self.queryManagedDisplays(connectionID: queryID) } }

    public func spaces(for windowID: CGWindowID, options: UInt32 = 0x7) -> [UInt64] {
        guard windowID != kCGNullWindowID else { return [] }
        return connection.withQueryConnection { queryID in
            if let source { return source.windowSpaces(queryID, windowID, options) }
            let ids: [UInt32] = [windowID]
            guard let spaces = rasm_sls_window_spaces_copy(queryID, ids.span, options) as? [NSNumber] else { return [] }
            return spaces.map(\.uint64Value)
        }
    }

    public func activeSpace(for displayUUID: UUID) -> UInt64? { managedDisplays().first { display in display.displayUUID == displayUUID }?.currentSpaceID }

    public func currentSpacesByDisplay() -> [UUID: UInt64] {
        Dictionary(managedDisplays().compactMap { display in display.currentSpaceID.map { spaceID in (display.displayUUID, spaceID) } }, uniquingKeysWith: { first, _ in first })
    }

    private static func queryManagedDisplays(connectionID: Int32) -> [ManagedDisplayRecord] {
        if #_hasSymbol(SLSWindowQueryWindows), #_hasSymbol(SLSWindowQueryResultCopyManagedDisplays), #_hasSymbol(SLSManagedDisplayIteratorAdvance), #_hasSymbol(SLSManagedDisplayIteratorGetUUIDBytes),
            #_hasSymbol(SLSManagedDisplayIteratorCopyManagedSpaces)
        {
            SLSWindowQueryWindows(connectionID, [] as CFArray, ([.spaces, .managedDisplays] as WindowQueryOptions).rawValue).flatMap(SLSWindowQueryResultCopyManagedDisplays).map { displays in
                sequence(state: displays) { SLSManagedDisplayIteratorAdvance($0) ? $0 : nil }.map { display in
                    ManagedDisplayRecord(
                        displayUUID: withUnsafeBytes(of: SLSManagedDisplayIteratorGetUUIDBytes(display)) { raw in unsafe UUID(uuid: raw.loadUnaligned(as: uuid_t.self)) },
                        spaces: spaces(SLSManagedDisplayIteratorCopyManagedSpaces(display)))
                }
            } ?? []
        } else {
            []
        }
    }

    static func queryWindows(connectionID: Int32, windowIDs: [CGWindowID], options: WindowQueryOptions, fields: WindowSnapshotFields) -> [WindowRecord] {
        if #_hasSymbol(SLSWindowQueryWindows), #_hasSymbol(SLSWindowQueryResultCopyWindows), #_hasSymbol(SLSWindowIteratorAdvance), #_hasSymbol(SLSWindowIteratorGetWindowID),
            #_hasSymbol(SLSWindowIteratorGetParentID), #_hasSymbol(SLSWindowIteratorGetPID), #_hasSymbol(SLSWindowIteratorGetOwner), #_hasSymbol(SLSWindowIteratorGetLevel),
            #_hasSymbol(SLSWindowIteratorGetBounds), #_hasSymbol(SLSWindowIteratorGetAttributes), #_hasSymbol(SLSWindowIteratorGetAlpha), #_hasSymbol(SLSWindowIteratorGetTags),
            #_hasSymbol(SLSWindowIteratorCopyTitle), #_hasSymbol(SLSWindowIteratorGetResolvedCornerRadii), #_hasSymbol(SLSWindowIteratorCopySpaces)
        {
            SLSWindowQueryWindows(connectionID, windowIDs as CFArray, options.rawValue).flatMap(SLSWindowQueryResultCopyWindows).map { windows in
                sequence(state: windows) { SLSWindowIteratorAdvance($0) ? $0 : nil }.compactMap { window in
                    switch (SLSWindowIteratorGetWindowID(window), SLSWindowIteratorGetParentID(window)) {
                    case (kCGNullWindowID, _): nil
                    case let (id, parent):
                        WindowRecord(
                            id: id, ownerPID: SLSWindowIteratorGetPID(window), bounds: SLSWindowIteratorGetBounds(window), parentID: parent == kCGNullWindowID ? nil : parent,
                            ownerConnection: SLSWindowIteratorGetOwner(window), level: SLSWindowIteratorGetLevel(window),
                            title: fields.contains(.title) ? SLSWindowIteratorCopyTitle(window) as String? : nil, alpha: SLSWindowIteratorGetAlpha(window),
                            attributes: SLSWindowIteratorGetAttributes(window), tags: WindowTags(rawValue: SLSWindowIteratorGetTags(window)),
                            cornerRadii: fields.contains(.cornerRadii)
                                ? (SLSWindowIteratorGetResolvedCornerRadii(window) as? [NSNumber]).flatMap { radii in
                                    radii.count == 4
                                        ? BezelRadii(topLeading: radii[0].doubleValue, topTrailing: radii[1].doubleValue, bottomLeading: radii[3].doubleValue, bottomTrailing: radii[2].doubleValue)
                                        : nil
                                } : nil, spaceIDs: options.contains(.spaces) ? spaces(SLSWindowIteratorCopySpaces(window)).map(\.id) : [])
                    }
                }
            } ?? []
        } else {
            []
        }
    }

    private static func findWindow(at point: CGPoint, connectionID: Int32) -> (windowID: CGWindowID, ownerConnection: Int32, localPoint: CGPoint)? {
        if #_hasSymbol(unsafe SLSFindWindowByGeometry), #_hasSymbol(unsafe SLSFindWindowAndOwner) {
            unsafe hit { local, window, owner in unsafe SLSFindWindowByGeometry(connectionID, 0, 1, 0, [point], local, window, owner) }
                ?? hit { local, window, owner in unsafe SLSFindWindowAndOwner(connectionID, 0, 1, 0, [point], local, window, owner) }
        } else {
            nil
        }
    }

    @unsafe private static func hit(
        _ find: (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<Int32>) -> CGError
    ) -> (windowID: CGWindowID, ownerConnection: Int32, localPoint: CGPoint)? {
        var localPoint = CGPoint.zero
        var windowID = kCGNullWindowID
        var ownerConnection: Int32 = 0
        return unsafe find(&localPoint, &windowID, &ownerConnection) == .success && windowID != kCGNullWindowID ? (windowID, ownerConnection, localPoint) : nil
    }

    private static func spaces(_ iterator: SLSSpaceIterator?) -> [SpaceRecord] {
        if #_hasSymbol(SLSSpaceIteratorAdvance), #_hasSymbol(SLSSpaceIteratorGetSpaceID), #_hasSymbol(SLSSpaceIteratorGetType), #_hasSymbol(SLSSpaceIteratorGetAttributes) {
            iterator.map { spaces in
                sequence(state: spaces) { SLSSpaceIteratorAdvance($0) ? $0 : nil }.map { space in
                    SpaceRecord(id: SLSSpaceIteratorGetSpaceID(space), rawType: SLSSpaceIteratorGetType(space), attributes: SpaceAttributes(rawValue: SLSSpaceIteratorGetAttributes(space)))
                }
            } ?? []
        } else {
            []
        }
    }
}
