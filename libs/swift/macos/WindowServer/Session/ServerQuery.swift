@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Foundation
internal import PrivateSPI.SkyLightQuery
internal import PrivateSPI.SkyLightSpaces
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowQueryOptions: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let spaces = Self(rawValue: SLSWindowQueryOptions.spaces.rawValue)
    public static let managedDisplays = Self(rawValue: SLSWindowQueryOptions.managedDisplays.rawValue)
}

public struct WindowSnapshotFields: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let cornerRadii = Self(rawValue: SLSWindowSnapshotFlags.cornerRadii.rawValue)
    public static let title = Self(rawValue: 1 << 1)
    public static let standard: Self = [.cornerRadii, .title]
}

public struct SpaceAttributes: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let orderedIn = Self(rawValue: SLSSpaceAttributes.orderedIn.rawValue)
}

public struct WindowTags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let document = Self(rawValue: SLSWindowTags.document.rawValue)
    public static let floating = Self(rawValue: SLSWindowTags.floating.rawValue)
    public static let noDockBadge = Self(rawValue: SLSWindowTags.noDockBadge.rawValue)
    public static let disableShadow = Self(rawValue: SLSWindowTags.disableShadow.rawValue)
    public static let attached = Self(rawValue: SLSWindowTags.attached.rawValue)
    public static let ignoreEvents = Self(rawValue: SLSWindowTags.ignoreEvents.rawValue)
    public static let sticky = Self(rawValue: SLSWindowTags.sticky.rawValue)
    public static let hideOnDeactivate = Self(rawValue: SLSWindowTags.hideOnDeactivate.rawValue)
    public static let avoidsActivation = Self(rawValue: SLSWindowTags.avoidsActivation.rawValue)
    public static let preventsActivation = Self(rawValue: SLSWindowTags.preventsActivation.rawValue)
    public static let ignoresCycle = Self(rawValue: SLSWindowTags.ignoresCycle.rawValue)
    public static let ignoreAsFront = Self(rawValue: SLSWindowTags.ignoreAsFront.rawValue)
    public static let permittedBeforeLogin = Self(rawValue: SLSWindowTags.permittedBeforeLogin.rawValue)
    public static let modal = Self(rawValue: SLSWindowTags.modal.rawValue)
    public static let avoidsCapture = Self(rawValue: SLSWindowTags.avoidsCapture.rawValue)
    public static let ignoreForExpose = Self(rawValue: SLSWindowTags.ignoreForExpose.rawValue)
    public static let hidden = Self(rawValue: SLSWindowTags.hidden.rawValue)
    public static let includeInCycle = Self(rawValue: SLSWindowTags.includeInCycle.rawValue)
    public static let fullscreen = Self(rawValue: SLSWindowTags.fullscreen.rawValue)
    public static let superSticky = Self(rawValue: SLSWindowTags.superSticky.rawValue)
    public static let attachesToMenuBar = Self(rawValue: SLSWindowTags.attachesToMenuBar.rawValue)
    public static let mergesWithMenuBar = Self(rawValue: SLSWindowTags.mergesWithMenuBar.rawValue)
    public static let desktopPicture = Self(rawValue: SLSWindowTags.desktopPicture.rawValue)
    public static let neverFlattenDuringSwipes = Self(rawValue: SLSWindowTags.neverFlattenDuringSwipes.rawValue)
    public static let fullscreenCapable = Self(rawValue: SLSWindowTags.fullscreenCapable.rawValue)
    public static let fullscreenTileCapable = Self(rawValue: SLSWindowTags.fullscreenTileCapable.rawValue)
    public static let minimized = Self(rawValue: SLSWindowTags.minimized.rawValue)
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
        id: CGWindowID,
        ownerPID: pid_t,
        bounds: CGRect,
        parentID: CGWindowID? = nil,
        ownerConnection: Int32 = 0,
        level: Int32 = 0,
        title: String? = nil,
        alpha: Float = 1,
        attributes: UInt32 = 0,
        tags: WindowTags = [],
        cornerRadii: BezelRadii? = nil,
        spaceIDs: [UInt64] = [],
        ownerName: String? = nil,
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

    public var isMinimized: Bool { tags.contains(.minimized) }
    public var isFloating: Bool { tags.contains(.floating) }
    public var isModal: Bool { tags.contains(.modal) }
    public var isSticky: Bool { tags.contains(.sticky) }
    public var isDocument: Bool { tags.contains(.document) }
    public var isFullscreen: Bool { tags.contains(.fullscreen) }

    public var resolvedCornerRadii: BezelRadii {
        cornerRadii
            ?? BezelRadii(
                topLeading: BezelRadii.standardWindowCorner,
                topTrailing: BezelRadii.standardWindowCorner,
                bottomLeading: BezelRadii.standardWindowCorner,
                bottomTrailing: BezelRadii.standardWindowCorner,
            )
    }
}

extension BezelRadii {
    public static let standardWindowCorner: CGFloat = 16
}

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

    public var currentSpaceID: UInt64? {
        spaces.first(where: \.isOrderedIn)?.id ?? spaces.first?.id
    }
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
        minSize: CGSize(width: 48, height: 48),
        allowedLevels: 0...0,
        excludedPIDs: [],
        excludedProcessNames: [],
        excludeSticky: false,
        excludeChildren: false,
        requireDocumentOrFloating: false,
        includeMinimized: false,
        minimumAlpha: 0.01,
    )

    public static let strict = Self(
        minSize: CGSize(width: 48, height: 48),
        allowedLevels: Int32(CGWindowLevelForKey(.normalWindow))...Int32(CGWindowLevelForKey(.mainMenuWindow) - 1),
        excludedPIDs: [],
        excludedProcessNames: ["PIPAgent", "NotificationCenter", "notificationcenterui"],
        excludeSticky: false,
        excludeChildren: true,
        requireDocumentOrFloating: true,
        includeMinimized: false,
        minimumAlpha: 0.01,
    )

    // --- [INITIALIZATION]

    public init(
        minSize: CGSize = CGSize(width: 48, height: 48),
        allowedLevels: ClosedRange<Int32> = 0...0,
        excludedPIDs: Set<pid_t> = [],
        excludedProcessNames: Set<String> = [],
        excludeSticky: Bool = false,
        excludeChildren: Bool = false,
        requireDocumentOrFloating: Bool = false,
        includeMinimized: Bool = false,
        minimumAlpha: Float = 0.01,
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
        let excludedByName =
            !excludedProcessNames.isEmpty
            && (processName ?? record.ownerName).map(excludedProcessNames.contains) == true
        return allowedLevels.contains(record.level)
            && !excludedPIDs.contains(record.ownerPID)
            && !excludedByName
            && record.alpha >= minimumAlpha
            && record.bounds.width >= minSize.width
            && record.bounds.height >= minSize.height
            && (!excludeSticky || !record.isSticky)
            && (!excludeChildren || record.parentID == nil)
            && (!requireDocumentOrFloating || record.isDocument || record.isFloating)
            && (includeMinimized || !record.isMinimized)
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
        windowSpaces: @escaping @Sendable (Int32, CGWindowID, UInt32) -> [UInt64] = { _, _, _ in [] },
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

    public func allWindows(
        options: WindowQueryOptions = [.spaces],
        fields: WindowSnapshotFields? = nil,
    ) -> [WindowRecord] {
        let resolvedFields = fields ?? (options.isEmpty ? [] : .standard)
        return connection.withQueryConnection { queryID in
            source?.windowsByID(queryID, [], options, resolvedFields)
                ?? Self.queryWindows(connectionID: queryID, windowIDs: [], options: options, fields: resolvedFields)
        }
    }

    public func windows(matching policy: WindowFilterPolicy = .standard) -> [WindowRecord] {
        matching(allWindows(options: [.spaces]), policy: policy)
    }

    public func windows(on spaceID: UInt64, matching policy: WindowFilterPolicy = .standard) -> [WindowRecord] {
        matching(allWindows(options: [.spaces]).filter { record in record.spaceIDs.contains(spaceID) }, policy: policy)
    }

    private func matching(_ records: [WindowRecord], policy: WindowFilterPolicy) -> [WindowRecord] {
        guard !policy.excludedProcessNames.isEmpty else { return records.filter { policy.matches($0) } }
        let names = Dictionary(
            records.compactMap { record in record.ownerName.map { (record.ownerPID, $0) } },
            uniquingKeysWith: { first, _ in first },
        )
        let missing = Set(records.map(\.ownerPID)).subtracting(names.keys)
        let resolvedNames = names.merging(
            Dictionary(uniqueKeysWithValues: missing.compactMap { pid in connection.processDisplayName(of: pid).map { (pid, $0) } }),
            uniquingKeysWith: { first, _ in first },
        )
        return records.filter { record in policy.matches(record, processName: record.ownerName ?? resolvedNames[record.ownerPID]) }
    }

    public func window(
        id: CGWindowID,
        options: WindowQueryOptions = [.spaces],
        fields: WindowSnapshotFields = .standard,
    ) -> WindowRecord? {
        guard id != kCGNullWindowID else { return nil }
        return connection.withQueryConnection { queryID in
            let records =
                source?.windowsByID(queryID, [id], options, fields)
                ?? Self.queryWindows(connectionID: queryID, windowIDs: [id], options: options, fields: fields)
            return records.first { record in record.id == id }
        }
    }

    public func frontmostWindow(excludingWindowID: CGWindowID? = nil, matching policy: WindowFilterPolicy = .standard) -> WindowRecord? {
        windows(matching: policy).first { record in record.id != excludingWindowID }
    }

    public func window(at point: CGPoint, excludingWindowID: CGWindowID? = nil) -> WindowRecord? {
        let hit: (windowID: CGWindowID, ownerConnection: Int32, localPoint: CGPoint)? = connection.withQueryConnection { queryID in
            if let source {
                return source.geometryWindowAtPoint(point, queryID) ?? source.windowUnderPoint(point, queryID)
            }
            if let geometryHit = unsafe Self.findWindow(
                at: point,
                connectionID: queryID,
                finder: { conn, pt, local, wid, owner in
                    unsafe rasm_sls_geometry_window_find(conn, pt, local, wid, owner)
                },
            ) {
                return geometryHit
            }
            return unsafe Self.findWindow(
                at: point,
                connectionID: queryID,
                finder: { conn, pt, local, wid, owner in
                    unsafe rasm_sls_window_and_owner_find(conn, pt, local, wid, owner)
                },
            )
        }
        if let hit, hit.windowID != excludingWindowID, let matched = window(id: hit.windowID) {
            return matched
        }
        return allWindows(options: [.spaces]).first { record in
            record.id != excludingWindowID && record.bounds.contains(point)
        }
    }

    public func managedDisplays() -> [ManagedDisplayRecord] {
        connection.withQueryConnection { queryID in
            source?.managedDisplays(queryID) ?? Self.queryManagedDisplays(connectionID: queryID)
        }
    }

    public func spaces(for windowID: CGWindowID, options: UInt32 = 0x7) -> [UInt64] {
        guard windowID != kCGNullWindowID else { return [] }
        return connection.withQueryConnection { queryID in
            if let source {
                return source.windowSpaces(queryID, windowID, options)
            }
            let ids: [UInt32] = [windowID]
            guard let spaces = rasm_sls_window_spaces_copy(queryID, ids.span, options) as? [NSNumber] else { return [] }
            return spaces.map(\.uint64Value)
        }
    }

    public func activeSpace(for displayUUID: UUID) -> UInt64? {
        managedDisplays().first { display in display.displayUUID == displayUUID }?.currentSpaceID
    }

    public func currentSpacesByDisplay() -> [UUID: UInt64] {
        Dictionary(
            managedDisplays().compactMap { display in display.currentSpaceID.map { spaceID in (display.displayUUID, spaceID) } },
            uniquingKeysWith: { first, _ in first },
        )
    }

    private static func queryManagedDisplays(connectionID: Int32) -> [ManagedDisplayRecord] {
        let queryOptions: SLSWindowQueryOptions = [.spaces, .managedDisplays]
        guard
            let query = rasm_sls_window_query_windows_create(connectionID, [] as CFArray, queryOptions),
            let iterator = query.managedDisplays()
        else { return [] }
        return sequence(state: iterator) { iter in
            rasm_sls_managed_display_iterator_advance(iter) ? iter : nil
        }.map { iter in
            ManagedDisplayRecord(
                displayUUID: makeUUID(from: rasm_sls_managed_display_iterator_uuid_bytes_get(iter)),
                spaces: readSpaces(rasm_sls_managed_display_iterator_spaces_copy(iter)),
            )
        }
    }

    private static func queryWindows(
        connectionID: Int32,
        windowIDs: [CGWindowID],
        options: WindowQueryOptions,
        fields: WindowSnapshotFields,
    ) -> [WindowRecord] {
        let cfIDs = windowIDs.map(NSNumber.init(value:)) as CFArray
        let spiOptions = SLSWindowQueryOptions(rawValue: options.rawValue)
        guard
            let query = rasm_sls_window_query_windows_create(connectionID, cfIDs, spiOptions),
            let iterator = query.windows()
        else { return [] }
        let snapshotFlags: SLSWindowSnapshotFlags = fields.contains(.cornerRadii) ? [.cornerRadii] : []
        let fetchTitle = fields.contains(.title)
        let fetchSpaces = options.contains(.spaces)
        return sequence(state: iterator) { iter -> WindowRecord?? in
            var snapshot = SLSWindowSnapshot()
            guard unsafe iter.next(flags: snapshotFlags, into: &snapshot) else { return nil }
            guard snapshot.window_id != kCGNullWindowID else { return .some(nil) }
            let cornerRadii: BezelRadii? =
                snapshot.has_corner_radii != 0
                ? BezelRadii(
                    topLeading: snapshot.corner_radii.top_leading,
                    topTrailing: snapshot.corner_radii.top_trailing,
                    bottomLeading: snapshot.corner_radii.bottom_leading,
                    bottomTrailing: snapshot.corner_radii.bottom_trailing,
                )
                : nil
            let title: String? = fetchTitle ? (iter.copyTitle() as String?) : nil
            let spaceIDs: [UInt64] = fetchSpaces ? readSpaces(iter.copySpaces()).map(\.id) : []
            return .some(
                WindowRecord(
                    id: snapshot.window_id,
                    ownerPID: snapshot.owner_pid,
                    bounds: snapshot.bounds,
                    parentID: snapshot.parent_id == kCGNullWindowID ? nil : snapshot.parent_id,
                    ownerConnection: snapshot.owner_connection,
                    level: snapshot.level,
                    title: title,
                    alpha: snapshot.alpha,
                    attributes: snapshot.attributes,
                    tags: WindowTags(rawValue: snapshot.tags),
                    cornerRadii: cornerRadii,
                    spaceIDs: spaceIDs,
                )
            )
        }.compactMap(\.self)
    }

    @unsafe
    private static func findWindow(
        at point: CGPoint,
        connectionID: Int32,
        finder: (Int32, CGPoint, UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Int32>) -> Int32,
    ) -> (windowID: CGWindowID, ownerConnection: Int32, localPoint: CGPoint)? {
        var localPoint = CGPoint.zero
        var windowID: UInt32 = 0
        var ownerConnection: Int32 = 0
        let status = unsafe CGError(rawValue: finder(connectionID, point, &localPoint, &windowID, &ownerConnection)) ?? .failure
        guard status == .success, windowID != kCGNullWindowID else { return nil }
        return (windowID, ownerConnection, localPoint)
    }

    private static func readSpaces(_ iterator: SLSSpaceIterator?) -> [SpaceRecord] {
        guard let iterator else { return [] }
        return sequence(state: iterator) { iter in
            rasm_sls_space_iterator_advance(iter) ? iter : nil
        }.map { iter in
            SpaceRecord(
                id: rasm_sls_space_iterator_id_get(iter),
                rawType: rasm_sls_space_iterator_type_get(iter),
                attributes: SpaceAttributes(rawValue: rasm_sls_space_iterator_attributes_get(iter)),
            )
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func makeUUID(from bytes: CFUUIDBytes) -> UUID {
    UUID(
        uuid: (
            bytes.byte0, bytes.byte1, bytes.byte2, bytes.byte3,
            bytes.byte4, bytes.byte5, bytes.byte6, bytes.byte7,
            bytes.byte8, bytes.byte9, bytes.byte10, bytes.byte11,
            bytes.byte12, bytes.byte13, bytes.byte14, bytes.byte15,
        )
    )
}
