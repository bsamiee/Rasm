internal import AppKit
public import CasePaths
public import CoreGraphics
internal import CryptoKit
public import Encoding
internal import Foundation
internal import PrivateSPI.SkyLightSession
internal import Synchronization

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
    package var currentSystemCursorName: @Sendable (Int32) -> String?
    package var currentGlobalCursorDescriptor: @Sendable (Int32) -> DesktopCursor.Shape?

    package init(
        cursorSeed: @escaping @Sendable () -> Int32 = { 0 },
        cursorLocation: @escaping @Sendable (Int32) -> CGPoint? = { _ in nil },
        cursorScale: @escaping @Sendable (Int32) -> Double = { _ in 1 },
        warpCursor: @escaping @Sendable (CGPoint, Int32) -> CGError = { _, _ in .failure },
        currentSystemCursorName: @escaping @Sendable (Int32) -> String? = { _ in nil },
        currentGlobalCursorDescriptor: @escaping @Sendable (Int32) -> DesktopCursor.Shape? = { _ in nil },
    ) {
        self.cursorSeed = cursorSeed
        self.cursorLocation = cursorLocation
        self.cursorScale = cursorScale
        self.warpCursor = warpCursor
        self.currentSystemCursorName = currentSystemCursorName
        self.currentGlobalCursorDescriptor = currentGlobalCursorDescriptor
    }

    package static func skyLight() -> Self {
        let cache = SkyLightCursorCache()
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
                cache.currentSystemCursorName(connectionID: connectionID)
            },
            currentGlobalCursorDescriptor: { connectionID in
                cache.currentGlobalCursorDescriptor(connectionID: connectionID)
            },
        )
    }
}

private final class SkyLightCursorCache: Sendable {
    private struct SystemDescriptor: Sendable {
        let name: String
        let hash: String
    }

    private let cachedSystemDescriptors = Mutex<[SystemDescriptor]?>(nil)
    private let warmingStarted = Atomic<Bool>(false)

    func currentSystemCursorName(connectionID: Int32) -> String? {
        scheduleWarmupIfNeeded(connectionID: connectionID)
        guard let descriptors = cachedSystemDescriptors.withLock({ $0 }), let global = readGlobalCursorData(connectionID: connectionID) else {
            return nil
        }
        let digest = Hex.encode(SHA256.hash(data: global.bytes))
        return descriptors.first(where: { descriptor in descriptor.hash == digest })?.name
    }

    func currentGlobalCursorDescriptor(connectionID: Int32) -> DesktopCursor.Shape? {
        if let systemName = currentSystemCursorName(connectionID: connectionID) {
            return .system(name: systemName)
        }
        guard let global = readGlobalCursorData(connectionID: connectionID) else { return nil }
        return .custom(
            width: Int(global.info.bounds.width.rounded()),
            height: Int(global.info.bounds.height.rounded()),
            hotSpot: global.info.hot_spot,
            hash: Hex.encode(SHA256.hash(data: global.bytes)),
        )
    }

    private func scheduleWarmupIfNeeded(connectionID: Int32) {
        let (_, shouldStart) = warmingStarted.compareExchange(expected: false, desired: true, ordering: .relaxed)
        guard shouldStart else { return }
        Task { @MainActor [weak self] in
            await self?.warmSystemCursorTable(connectionID: connectionID)
        }
    }

    private func warmSystemCursorTable(connectionID: Int32) async {
        guard cachedSystemDescriptors.withLock({ $0 == nil }) else { return }
        let coreEntries = await MainActor.run {
            Self.systemCursorTable.compactMap { entry -> (name: String, coreType: Int32)? in
                var coreType: Int32 = 0
                guard unsafe rasm_sls_cursor_core_type_get(entry.cursor as CFTypeRef, &coreType) else { return nil }
                return (entry.name, coreType)
            }
        }
        let coreDescriptors = coreEntries.compactMap { entry in
            readCoreCursorData(coreType: entry.coreType, connectionID: connectionID).map { data in
                SystemDescriptor(name: entry.name, hash: Hex.encode(SHA256.hash(data: data.bytes)))
            }
        }
        let systemDescriptors = (Int32(0)..<48).compactMap { cursorID -> SystemDescriptor? in
            guard
                let namePointer = unsafe rasm_sls_system_cursor_name_get(cursorID),
                let data = readSystemCursorData(cursorID: cursorID, connectionID: connectionID)
            else { return nil }
            return SystemDescriptor(name: unsafe String(cString: namePointer), hash: Hex.encode(SHA256.hash(data: data.bytes)))
        }
        cachedSystemDescriptors.withLock { current in
            if current == nil {
                current = coreDescriptors + systemDescriptors
            }
        }
    }

    private func readGlobalCursorData(connectionID: Int32) -> (bytes: [UInt8], info: SLSCursorImageInfo)? {
        unsafe readCursorImageData(
            readSize: { sizePtr in unsafe rasm_sls_global_cursor_data_size_get(connectionID, sizePtr) },
            readData: { buf, sizePtr, infoPtr in unsafe rasm_sls_global_cursor_data_read(connectionID, buf, sizePtr, infoPtr) },
        )
    }

    private func readCoreCursorData(coreType: Int32, connectionID: Int32) -> (bytes: [UInt8], info: SLSCursorImageInfo)? {
        unsafe readCursorImageData(
            readSize: { sizePtr in unsafe rasm_sls_core_cursor_data_size_get(connectionID, coreType, sizePtr) },
            readData: { buf, sizePtr, infoPtr in unsafe rasm_sls_core_cursor_data_read(connectionID, coreType, buf, sizePtr, infoPtr) },
        )
    }

    private func readSystemCursorData(cursorID: Int32, connectionID: Int32) -> (bytes: [UInt8], info: SLSCursorImageInfo)? {
        unsafe readCursorImageData(
            readSize: { sizePtr in unsafe rasm_sls_system_cursor_data_size_get(connectionID, cursorID, sizePtr) },
            readData: { buf, sizePtr, infoPtr in unsafe rasm_sls_system_cursor_data_read(connectionID, cursorID, buf, sizePtr, infoPtr) },
        )
    }

    @unsafe
    private func readCursorImageData(
        readSize: (UnsafeMutablePointer<Int32>) -> Int32,
        readData: (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<SLSCursorImageInfo>) -> Int32,
    ) -> (bytes: [UInt8], info: SLSCursorImageInfo)? {
        var size: Int32 = 0
        let sizeStatus = unsafe CGError(rawValue: readSize(&size)) ?? .failure
        guard sizeStatus == .success, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(size))
        var actualSize = size
        var info = SLSCursorImageInfo(bounds: .zero, hot_spot: .zero, length: 0, row_bytes: 0, depth: 0, components: 0, bits: 0, frames: 0, duration: 0)
        let readStatus = buffer.withUnsafeMutableBytes { rawBuffer -> CGError in
            unsafe CGError(rawValue: readData(rawBuffer.baseAddress, &actualSize, &info)) ?? .failure
        }
        guard readStatus == .success else { return nil }
        let trimmed = actualSize >= 0 ? Array(buffer.prefix(Int(actualSize))) : buffer
        return (trimmed, info)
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
        self.init(connection: connection, source: .skyLight())
    }

    package init(connection: ServerConnection, source: CursorSource) {
        self.connection = connection
        self.source = source
    }

    // --- [READS]

    public func currentCursor(windows: [WindowRecord] = []) -> DesktopCursor? {
        guard let location = source.cursorLocation(connection.sharedConnectionID) else { return nil }
        return DesktopCursor(
            location: location,
            scale: source.cursorScale(connection.sharedConnectionID),
            seed: source.cursorSeed(),
            shape: source.currentGlobalCursorDescriptor(connection.sharedConnectionID),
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
