internal import AsyncAlgorithms
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
package import Desktop
public import Foundation
internal import PrivateSPI.SkyLightSession
internal import Synchronization
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowQueryOptions: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let spaces = Self(rawValue: 1 << 2)
    public static let managedDisplays = Self(rawValue: 1 << 3)

    fileprivate var spi: SLSWindowQueryOptions {
        var options = SLSWindowQueryOptions()
        if contains(.spaces) { options.insert(.spaces) }
        if contains(.managedDisplays) { options.insert(.managedDisplays) }
        return options
    }
}

public struct SpaceAttributes: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let orderedIn = Self(rawValue: 1 << 0)

    fileprivate init(_ spi: SLSSpaceAttributes) {
        rawValue = spi.rawValue
    }
}

public struct WindowTags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let document = Self(rawValue: 1 << 0)
    public static let floating = Self(rawValue: 1 << 1)
    public static let modal = Self(rawValue: 1 << 3)
    public static let sticky = Self(rawValue: 1 << 11)
    public static let minimized = Self(rawValue: 1 << 60)

    fileprivate init(_ spi: SLSWindowTags) {
        rawValue = spi.rawValue
    }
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
    public let spaceIDs: [SpaceID]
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
        spaceIDs: [SpaceID] = [],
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

    public let id: SpaceID
    public let rawType: UInt32
    public let attributes: SpaceAttributes

    // --- [INITIALIZATION]

    public init(id: SpaceID, rawType: UInt32 = 0, attributes: SpaceAttributes = []) {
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

    public let displayUUID: DisplayUUID
    public let spaces: [SpaceRecord]

    // --- [INITIALIZATION]

    public init(displayUUID: DisplayUUID, spaces: [SpaceRecord]) {
        self.displayUUID = displayUUID
        self.spaces = spaces
    }

    // --- [PROJECTIONS]

    public var currentSpaceID: SpaceID? {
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
        guard allowedLevels.contains(record.level) else { return false }
        guard !excludedPIDs.contains(record.ownerPID) else { return false }
        if !excludedProcessNames.isEmpty, let resolvedName = processName ?? record.ownerName, excludedProcessNames.contains(resolvedName) {
            return false
        }
        guard record.alpha >= minimumAlpha else { return false }
        guard record.bounds.width >= minSize.width, record.bounds.height >= minSize.height else { return false }
        if excludeSticky, record.isSticky { return false }
        if excludeChildren, record.parentID != nil { return false }
        if requireDocumentOrFloating, !(record.isDocument || record.isFloating) { return false }
        if !includeMinimized, record.isMinimized { return false }
        return true
    }
}

package struct TopologySnapshot: Equatable, Sendable {
    // --- [PROPERTIES]

    package let workAreas: [Display.WorkArea]
    package let spacesByDisplay: [DisplayUUID: SpaceID]
    package let activeDisplayID: DisplayID?

    // --- [INITIALIZATION]

    package init(
        workAreas: [Display.WorkArea],
        spacesByDisplay: [DisplayUUID: SpaceID],
        activeDisplayID: DisplayID?,
    ) {
        self.workAreas = workAreas
        self.spacesByDisplay = spacesByDisplay
        self.activeDisplayID = activeDisplayID
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct WindowCatalogSource: Sendable {
    package typealias WindowHit = (windowID: CGWindowID, ownerConnection: Int32, localPoint: CGPoint)

    package var windows: @Sendable (Int32, WindowQueryOptions) -> [WindowRecord]
    package var managedDisplays: @Sendable (Int32) -> [ManagedDisplayRecord]
    package var windowUnderPoint: @Sendable (CGPoint, Int32) -> WindowHit?
    package var geometryWindowAtPoint: @Sendable (CGPoint, Int32) -> WindowHit?

    package init(
        windows: @escaping @Sendable (Int32, WindowQueryOptions) -> [WindowRecord] = { _, _ in [] },
        managedDisplays: @escaping @Sendable (Int32) -> [ManagedDisplayRecord] = { _ in [] },
        windowUnderPoint: @escaping @Sendable (CGPoint, Int32) -> WindowHit? = { _, _ in nil },
        geometryWindowAtPoint: @escaping @Sendable (CGPoint, Int32) -> WindowHit? = { _, _ in nil },
    ) {
        self.windows = windows
        self.managedDisplays = managedDisplays
        self.windowUnderPoint = windowUnderPoint
        self.geometryWindowAtPoint = geometryWindowAtPoint
    }

    package static let skyLight = Self(
        windows: { connectionID, options in
            guard
                let query = rasm_sls_window_query_windows_create(connectionID, [] as CFArray, UInt64(options.spi.rawValue)),
                let iterator = rasm_sls_window_query_result_windows_copy(query)
            else { return [] }
            return sequence(state: iterator) { iter in
                rasm_sls_window_iterator_advance(iter) ? iter : nil
            }.compactMap { iter -> WindowRecord? in
                let wid = rasm_sls_window_iterator_window_id_get(iter)
                guard wid != kCGNullWindowID else { return nil }
                let parent = rasm_sls_window_iterator_parent_id_get(iter)
                var rawRadii = SLSCornerRadii(top_leading: 0, top_trailing: 0, bottom_trailing: 0, bottom_leading: 0)
                let cornerRadii: BezelRadii? =
                    if unsafe rasm_sls_window_iterator_resolved_corner_radii_get(iter, &rawRadii) {
                        BezelRadii(
                            topLeading: rawRadii.top_leading,
                            topTrailing: rawRadii.top_trailing,
                            bottomLeading: rawRadii.bottom_leading,
                            bottomTrailing: rawRadii.bottom_trailing,
                        )
                    } else {
                        nil
                    }
                let spaceIDs = readSpaces(rasm_sls_window_iterator_spaces_copy(iter)).map(\.id)
                return WindowRecord(
                    id: wid,
                    ownerPID: rasm_sls_window_iterator_owner_pid_get(iter),
                    bounds: rasm_sls_window_iterator_bounds_get(iter),
                    parentID: parent == kCGNullWindowID ? nil : parent,
                    ownerConnection: rasm_sls_window_iterator_owner_connection_get(iter),
                    level: rasm_sls_window_iterator_level_get(iter),
                    title: rasm_sls_window_iterator_title_copy(iter) as String?,
                    alpha: rasm_sls_window_iterator_alpha_get(iter),
                    attributes: rasm_sls_window_iterator_attributes_get(iter),
                    tags: WindowTags(SLSWindowTags(rawValue: rasm_sls_window_iterator_tags_get(iter))),
                    cornerRadii: cornerRadii,
                    spaceIDs: spaceIDs,
                )
            }
        },
        managedDisplays: { connectionID in
            let queryOptions = UInt64(SLSWindowQueryOptions([.spaces, .managedDisplays]).rawValue)
            guard
                let query = rasm_sls_window_query_windows_create(connectionID, [] as CFArray, queryOptions),
                let iterator = rasm_sls_managed_display_iterator_copy(query)
            else { return [] }
            return sequence(state: iterator) { iter in
                rasm_sls_managed_display_iterator_advance(iter) ? iter : nil
            }.map { iter in
                ManagedDisplayRecord(
                    displayUUID: makeUUID(from: rasm_sls_managed_display_iterator_uuid_bytes_get(iter)),
                    spaces: readSpaces(rasm_sls_managed_display_iterator_spaces_copy(iter)),
                )
            }
        },
        windowUnderPoint: { point, connectionID in
            unsafe findWindow(at: point, connectionID: connectionID) { conn, pt, local, wid, owner in
                unsafe rasm_sls_window_and_owner_find(conn, pt, local, wid, owner)
            }
        },
        geometryWindowAtPoint: { point, connectionID in
            unsafe findWindow(at: point, connectionID: connectionID) { conn, pt, local, wid, owner in
                unsafe rasm_sls_geometry_window_find(conn, pt, local, wid, owner)
            }
        },
    )

    @unsafe
    private static func findWindow(
        at point: CGPoint,
        connectionID: Int32,
        finder: (Int32, CGPoint, UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Int32>) -> Int32,
    ) -> WindowHit? {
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
                attributes: SpaceAttributes(SLSSpaceAttributes(rawValue: rasm_sls_space_iterator_attributes_get(iter))),
            )
        }
    }
}

public final class WindowCatalog: Sendable {
    private let connection: ServerConnection
    private let source: WindowCatalogSource

    public convenience init(connection: ServerConnection) {
        self.init(connection: connection, source: .skyLight)
    }

    package init(connection: ServerConnection, source: WindowCatalogSource) {
        self.connection = connection
        self.source = source
    }

    public func allWindows(options: WindowQueryOptions = [.spaces]) -> [WindowRecord] {
        source.windows(connection.sharedConnectionID, options)
    }

    public func windows(matching policy: WindowFilterPolicy = .standard) -> [WindowRecord] {
        allWindows(options: [.spaces]).filter { record in
            matchesPolicy(record, policy: policy)
        }
    }

    public func windows(on spaceID: SpaceID, matching policy: WindowFilterPolicy = .standard) -> [WindowRecord] {
        allWindows(options: [.spaces]).filter { record in
            (record.spaceIDs.isEmpty || record.spaceIDs.contains(spaceID)) && matchesPolicy(record, policy: policy)
        }
    }

    private func matchesPolicy(_ record: WindowRecord, policy: WindowFilterPolicy) -> Bool {
        let resolvedName = policy.excludedProcessNames.isEmpty ? nil : (record.ownerName ?? connection.processDisplayName(of: record.ownerPID))
        return policy.matches(record, processName: resolvedName)
    }

    public func window(id: CGWindowID) -> WindowRecord? {
        allWindows(options: [.spaces]).first { record in record.id == id }
    }

    public func frontmostWindow(excludingWindowID: CGWindowID? = nil, matching policy: WindowFilterPolicy = .standard) -> WindowRecord? {
        windows(matching: policy).first { record in record.id != excludingWindowID }
    }

    public func window(at point: CGPoint, excludingWindowID: CGWindowID? = nil) -> WindowRecord? {
        if let hit = source.geometryWindowAtPoint(point, connection.sharedConnectionID)
            ?? source.windowUnderPoint(point, connection.sharedConnectionID),
            hit.windowID != excludingWindowID,
            let matched = window(id: hit.windowID)
        {
            return matched
        }
        return allWindows(options: [.spaces]).first { record in
            record.id != excludingWindowID && record.bounds.contains(point)
        }
    }

    public func managedDisplays() -> [ManagedDisplayRecord] {
        source.managedDisplays(connection.sharedConnectionID)
    }

    public func activeSpace(for displayUUID: DisplayUUID) -> SpaceID? {
        managedDisplays().first { display in display.displayUUID == displayUUID }?.currentSpaceID
    }

    public func currentSpacesByDisplay() -> [DisplayUUID: SpaceID] {
        Dictionary(
            managedDisplays().compactMap { display in display.currentSpaceID.map { spaceID in (display.displayUUID, spaceID) } },
            uniquingKeysWith: { first, _ in first },
        )
    }
}

package struct DisplayTopologyMonitor: Sendable {
    // --- [STREAMS]

    private let makeDisplayStream: @Sendable () -> AsyncStream<Void>
    private let makeSessionStream: @Sendable () -> AsyncStream<Void>
    private let makeSpaceStream: @Sendable () -> AsyncStream<WindowServerEvent>
    private let readSnapshot: @Sendable () async -> TopologySnapshot

    // --- [INITIALIZATION]

    package init(catalog: WindowCatalog, connection: ServerConnection) {
        self.init(
            displayChanges: {
                do {
                    return try Display.changes()
                } catch {
                    return AsyncStream { continuation in continuation.finish() }
                }
            },
            sessionChanges: {
                AsyncStream { continuation in
                    let task = Task {
                        for await _ in LoginSession.changes() {
                            continuation.yield(())
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { @Sendable _ in
                        task.cancel()
                    }
                }
            },
            spaceChanges: { connection.notifications(for: [.activeSpaceChanged]) },
            readSnapshot: {
                let workAreas = await MainActor.run {
                    Display.workAreas()
                }
                let activeDisplays = try? Display.active()
                let active = activeDisplays?.first(where: \.isMain)?.id ?? activeDisplays?.first?.id ?? workAreas.first?.id
                return TopologySnapshot(
                    workAreas: workAreas,
                    spacesByDisplay: catalog.currentSpacesByDisplay(),
                    activeDisplayID: active,
                )
            },
        )
    }

    package init(
        displayChanges: @escaping @Sendable () -> AsyncStream<Void>,
        sessionChanges: @escaping @Sendable () -> AsyncStream<Void>,
        spaceChanges: @escaping @Sendable () -> AsyncStream<WindowServerEvent>,
        readSnapshot: @escaping @Sendable () async -> TopologySnapshot,
    ) {
        makeDisplayStream = displayChanges
        makeSessionStream = sessionChanges
        makeSpaceStream = spaceChanges
        self.readSnapshot = readSnapshot
    }

    package func snapshots() -> AsyncStream<TopologySnapshot> {
        let makeDisplayStream = makeDisplayStream
        let makeSessionStream = makeSessionStream
        let makeSpaceStream = makeSpaceStream
        let readSnapshot = readSnapshot

        return AsyncStream { continuation in
            let task = Task {
                let snapshots = chain(
                    [()].async,
                    merge(
                        makeDisplayStream(),
                        makeSessionStream(),
                        makeSpaceStream().map { _ in () },
                    ),
                )
                .map { _ in await readSnapshot() }
                .removeDuplicates()
                for await snapshot in snapshots {
                    continuation.yield(snapshot)
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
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
