internal import AppKit
public import CasePaths
public import CoreGraphics
internal import CryptoKit
public import Encoding
internal import Foundation
internal import PrivateSPI.SkyLightCursor

// --- [MODELS] --------------------------------------------------------------------------

public struct DesktopCursor: Equatable, Hashable, Sendable {
    // --- [SHAPE]

    @CasePathable
    @TaggedEncodable
    @TaggedDecodable
    public enum Shape: Equatable, Hashable, Sendable {
        case system(name: String)
        case custom(width: Int, height: Int, hotSpot: CGPoint, hash: String)
    }

    // --- [PROPERTIES]

    public let location: CGPoint
    public let scale: Double
    public let seed: Int32
    public let shape: Shape?
    public let draggingFrame: CGRect?

    // --- [CONSTANTS]

    public static let draggingWindowLevel: Int32 = CGWindowLevelForKey(.draggingWindow)

    // --- [INITIALIZATION]

    public init(
        location: CGPoint,
        scale: Double = 1,
        seed: Int32 = 0,
        shape: Shape? = nil,
        draggingFrame: CGRect? = nil,
    ) {
        self.location = location
        self.scale = scale
        self.seed = seed
        self.shape = shape
        self.draggingFrame = draggingFrame
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct CursorSource: Sendable {
    package var cursorSeed: @Sendable () -> Int32
    package var cursorLocation: @Sendable (Int32) -> CGPoint?
    package var cursorScale: @Sendable (Int32) -> Double
    package var warpCursor: @Sendable (CGPoint, Int32) -> CGError
    package var currentSystemCursorName: @Sendable (Int32) async -> String?
    package var currentGlobalCursorDescriptor: @Sendable (Int32) async -> DesktopCursor.Shape?

    package init(
        cursorSeed: @escaping @Sendable () -> Int32 = { 0 },
        cursorLocation: @escaping @Sendable (Int32) -> CGPoint? = { _ in nil },
        cursorScale: @escaping @Sendable (Int32) -> Double = { _ in 1 },
        warpCursor: @escaping @Sendable (CGPoint, Int32) -> CGError = { _, _ in .failure },
        currentSystemCursorName: @escaping @Sendable (Int32) async -> String? = { _ in nil },
        currentGlobalCursorDescriptor: @escaping @Sendable (Int32) async -> DesktopCursor.Shape? = { _ in nil },
    ) {
        self.cursorSeed = cursorSeed
        self.cursorLocation = cursorLocation
        self.cursorScale = cursorScale
        self.warpCursor = warpCursor
        self.currentSystemCursorName = currentSystemCursorName
        self.currentGlobalCursorDescriptor = currentGlobalCursorDescriptor
    }

    package static func skyLight() -> Self {
        skyLight(runOnConnection: { connectionID, work in
            work(connectionID)
        })
    }

    package static func skyLight(connection: ServerConnection) -> Self {
        skyLight(runOnConnection: { _, work in
            connection.withQueryConnection { queryID in work(queryID) }
        })
    }

    private static func skyLight(
        runOnConnection:
            @escaping @Sendable (Int32, (Int32) -> (data: (bytes: [UInt8], info: SLSCursorImageInfo)?, status: CGError)) -> (
                data: (bytes: [UInt8], info: SLSCursorImageInfo)?, status: CGError
            )
    ) -> Self {
        let cache = SkyLightCursorCache(runOnConnection: runOnConnection)
        return Self(
            cursorSeed: { rasm_sls_cursor_seed_get() },
            cursorLocation: { connectionID in
                var location = CGPoint.zero
                let status = unsafe CGError(rawValue: rasm_sls_cursor_location_get(connectionID, &location)) ?? .failure
                return status == .success ? location : CGEvent(source: nil)?.location
            },
            cursorScale: { connectionID in
                var scale: Float = 1
                let status = unsafe CGError(rawValue: rasm_sls_cursor_scale_get(connectionID, &scale)) ?? .failure
                return status == .success && scale > 0 ? Double(scale) : 1
            },
            warpCursor: { location, connectionID in
                CGError(rawValue: rasm_sls_cursor_warp(connectionID, location)) ?? .failure
            },
            currentSystemCursorName: { connectionID in
                await cache.currentSystemCursorName(connectionID: connectionID)
            },
            currentGlobalCursorDescriptor: { connectionID in
                await cache.currentGlobalCursorDescriptor(connectionID: connectionID)
            },
        )
    }
}

private actor SkyLightCursorCache {
    typealias CursorRead = (data: (bytes: [UInt8], info: SLSCursorImageInfo)?, status: CGError)
    typealias ConnectionRunner = @Sendable (Int32, (Int32) -> CursorRead) -> CursorRead

    private enum ProbeResult {
        case matched(hash: String, name: String)
        case skipped
        case invalid
    }

    private static let consecutiveInvalidStopLimit = 8

    private let runOnConnection: ConnectionRunner
    private var cachedNamesByHash: [String: String]?
    private var inFlightWarmup: Task<[String: String], Never>?

    init(runOnConnection: @escaping ConnectionRunner) {
        self.runOnConnection = runOnConnection
    }

    func currentSystemCursorName(connectionID: Int32) async -> String? {
        let namesByHash = await resolveSystemCursorTable(connectionID: connectionID)
        guard let global = readGlobalCursorData(connectionID: connectionID) else { return nil }
        return namesByHash[Self.hashBytes(global.bytes)]
    }

    func currentGlobalCursorDescriptor(connectionID: Int32) async -> DesktopCursor.Shape? {
        let namesByHash = await resolveSystemCursorTable(connectionID: connectionID)
        guard let global = readGlobalCursorData(connectionID: connectionID) else { return nil }
        let digest = Self.hashBytes(global.bytes)
        return namesByHash[digest].map(DesktopCursor.Shape.system(name:))
            ?? .custom(
                width: Int(global.info.bounds.width.rounded()),
                height: Int(global.info.bounds.height.rounded()),
                hotSpot: global.info.hot_spot,
                hash: digest,
            )
    }

    private func resolveSystemCursorTable(connectionID: Int32) async -> [String: String] {
        if let cachedNamesByHash {
            return cachedNamesByHash
        }
        if let inFlightWarmup {
            return await inFlightWarmup.value
        }
        let runner = runOnConnection
        let task = Task {
            await Self.warmSystemCursorTable(connectionID: connectionID, runOnConnection: runner)
        }
        inFlightWarmup = task
        let resolved = await task.value
        cachedNamesByHash = resolved
        inFlightWarmup = nil
        return resolved
    }

    private static func warmSystemCursorTable(
        connectionID: Int32,
        runOnConnection: @escaping ConnectionRunner,
    ) async -> [String: String] {
        let coreEntries = await MainActor.run {
            systemCursorTable.compactMap { entry -> (name: String, coreType: Int32)? in
                var coreType: Int32 = 0
                guard unsafe rasm_sls_cursor_core_type_get(entry.cursor as CFTypeRef, &coreType) else { return nil }
                return (entry.name, coreType)
            }
        }
        let corePairs: [(String, String)] = coreEntries.compactMap { entry in
            runOnConnection(connectionID) { activeID in
                readCoreCursorData(coreType: entry.coreType, connectionID: activeID)
            }.data.map { data in
                (hashBytes(data.bytes), entry.name)
            }
        }
        let systemPairs: [(String, String)] = Array(
            sequence(state: (cursorID: Int32(0), invalidStreak: 0)) { state -> (String, String)?? in
                guard state.invalidStreak < consecutiveInvalidStopLimit else { return nil }
                let id = state.cursorID
                state.cursorID += 1
                switch probeSystemCursor(cursorID: id, connectionID: connectionID, runOnConnection: runOnConnection) {
                    case .matched(let hash, let name):
                        state.invalidStreak = 0
                        return .some((hash, name))
                    case .skipped:
                        state.invalidStreak = 0
                        return .some(nil)
                    case .invalid:
                        state.invalidStreak += 1
                        return .some(nil)
                }
            }.compactMap(\.self)
        )
        return Dictionary(corePairs + systemPairs, uniquingKeysWith: { first, _ in first })
    }

    private static func probeSystemCursor(
        cursorID: Int32,
        connectionID: Int32,
        runOnConnection: ConnectionRunner,
    ) -> ProbeResult {
        let namePointer = unsafe rasm_sls_system_cursor_name_get(cursorID)
        let readResult = runOnConnection(connectionID) { activeID in
            readSystemCursorDataWithStatus(cursorID: cursorID, connectionID: activeID)
        }
        switch (unsafe namePointer, readResult.data, readResult.status) {
            case (let pointer?, let data?, _):
                return .matched(hash: hashBytes(data.bytes), name: unsafe String(cString: pointer))
            case (nil, nil, .illegalArgument), (nil, nil, .invalidOperation), (nil, nil, .notImplemented):
                return .invalid
            default:
                return .skipped
        }
    }

    private static func hashBytes(_ bytes: [UInt8]) -> String {
        Hex.encode(SHA256.hash(data: bytes))
    }

    private func readGlobalCursorData(connectionID: Int32) -> (bytes: [UInt8], info: SLSCursorImageInfo)? {
        runOnConnection(connectionID) { activeID in
            Self.readCursorImageData(
                readSize: { size in unsafe rasm_sls_global_cursor_data_size_get(activeID, &size) },
                readData: { span, outLength, info in
                    unsafe rasm_sls_global_cursor_data_read(activeID, &span, &outLength, &info)
                },
            )
        }.data
    }

    private static func readCoreCursorData(coreType: Int32, connectionID: Int32) -> CursorRead {
        readCursorImageData(
            readSize: { size in unsafe rasm_sls_core_cursor_data_size_get(connectionID, coreType, &size) },
            readData: { span, outLength, info in
                unsafe rasm_sls_core_cursor_data_read(connectionID, coreType, &span, &outLength, &info)
            },
        )
    }

    private static func readSystemCursorDataWithStatus(
        cursorID: Int32,
        connectionID: Int32,
    ) -> (data: (bytes: [UInt8], info: SLSCursorImageInfo)?, status: CGError) {
        readCursorImageData(
            readSize: { size in unsafe rasm_sls_system_cursor_data_size_get(connectionID, cursorID, &size) },
            readData: { span, outLength, info in
                unsafe rasm_sls_system_cursor_data_read(connectionID, cursorID, &span, &outLength, &info)
            },
        )
    }

    private static func readCursorImageData(
        readSize: (inout Int32) -> Int32,
        readData: (inout MutableSpan<UInt8>, inout Int, inout SLSCursorImageInfo) -> Int32,
    ) -> (data: (bytes: [UInt8], info: SLSCursorImageInfo)?, status: CGError) {
        var size: Int32 = 0
        let sizeStatus = CGError(rawValue: readSize(&size)) ?? .failure
        guard sizeStatus == .success, size > 0 else { return (nil, sizeStatus) }
        var buffer = [UInt8](repeating: 0, count: Int(size))
        var actualLength = 0
        var info = SLSCursorImageInfo()
        let rawStatus: Int32 = {
            var span = buffer.mutableSpan
            return readData(&span, &actualLength, &info)
        }()
        let readStatus = CGError(rawValue: rawStatus) ?? .failure
        guard readStatus == .success else { return (nil, readStatus) }
        let trimmed = actualLength <= buffer.count ? Array(buffer.prefix(actualLength)) : buffer
        return ((trimmed, info), .success)
    }

    @MainActor
    private static var systemCursorTable: [(name: String, cursor: NSCursor)] {
        coreCursorEntries + resizeCursorEntries
    }

    @MainActor
    private static let coreCursorEntries: [(name: String, cursor: NSCursor)] = [
        ("arrow", .arrow),
        ("IBeam", .iBeam),
        ("crosshair", .crosshair),
        ("closedHand", .closedHand),
        ("openHand", .openHand),
        ("pointingHand", .pointingHand),
        ("zoomIn", .zoomIn),
        ("zoomOut", .zoomOut),
        ("disappearingItem", .disappearingItem),
        ("IBeamCursorForVerticalLayout", .iBeamCursorForVerticalLayout),
        ("operationNotAllowed", .operationNotAllowed),
        ("dragLink", .dragLink),
        ("dragCopy", .dragCopy),
        ("contextualMenu", .contextualMenu),
    ]

    @MainActor
    private static let resizeCursorEntries: [(name: String, cursor: NSCursor)] = [
        ("resizeLeft", .columnResize(directions: .left)),
        ("resizeRight", .columnResize(directions: .right)),
        ("resizeLeftRight", .columnResize),
        ("resizeUp", .rowResize(directions: .up)),
        ("resizeDown", .rowResize(directions: .down)),
        ("resizeUpDown", .rowResize),
        ("frameResizeUpDown", .frameResize(position: .top, directions: .all)),
        ("frameResizeLeftRight", .frameResize(position: .left, directions: .all)),
        ("frameResizeDiagonalDown", .frameResize(position: .topLeft, directions: .all)),
        ("frameResizeDiagonalUp", .frameResize(position: .topRight, directions: .all)),
    ]
}

public final class CursorController: Sendable {
    // --- [PROPERTIES]

    private let connection: ServerConnection
    private let source: CursorSource

    // --- [INITIALIZATION]

    public convenience init(connection: ServerConnection) {
        self.init(connection: connection, source: .skyLight(connection: connection))
    }

    package init(connection: ServerConnection, source: CursorSource) {
        self.connection = connection
        self.source = source
    }

    // --- [READS]

    public func cursorLocation() -> CGPoint? {
        connection.withQueryConnection { queryID in
            source.cursorLocation(queryID)
        }
    }

    public func currentCursor(windows: [WindowRecord] = []) async -> DesktopCursor? {
        let snapshot: (location: CGPoint, scale: Double)? = connection.withQueryConnection { queryID in
            guard let location = source.cursorLocation(queryID) else { return nil }
            return (location, source.cursorScale(queryID))
        }
        guard let snapshot else { return nil }
        let shape = await source.currentGlobalCursorDescriptor(connection.queryConnectionID)
        return DesktopCursor(
            location: snapshot.location,
            scale: snapshot.scale,
            seed: source.cursorSeed(),
            shape: shape,
            draggingFrame: draggingFrame(in: windows),
        )
    }

    public func draggingFrame(in windows: [WindowRecord]) -> CGRect? {
        windows.first(where: { window in
            window.level == DesktopCursor.draggingWindowLevel && window.alpha > 0 && !window.bounds.isEmpty
        })?.bounds
    }

    // --- [WRITES]

    public func warp(to location: CGPoint) throws(WindowServerError) {
        let status = source.warpCursor(location, connection.sharedConnectionID)
        guard status == .success else {
            throw WindowServerError(status, subject: "SLSWarpCursorPosition")
        }
    }
}
