public import Errors
internal import AppKit
public import CasePaths
internal import CoreFoundation
public import CoreGraphics
internal import CryptoKit
internal import Dispatch
public import Encoding
internal import Foundation
internal import PrivateSPI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol CoreCursorTyped { @objc(_coreCursorType) var coreCursorType: Int { get } }

// --- [MODELS] --------------------------------------------------------------------------

public struct DesktopCursor: Equatable, Hashable, Sendable {
    // --- [SHAPE]

    @CasePathable @TaggedCodable public enum Shape: Equatable, Hashable, Sendable {
        case system(name: String)
        case custom(digest: String, hotSpot: CGPoint, size: CGSize)
    }

    // --- [PROPERTIES]

    public let location: CGPoint
    public let scale: Double
    public let seed: Int32
    public let shape: Shape?
    public let draggingFrame: CGRect?

    public static let draggingWindowLevel: Int32 = CGWindowLevelForKey(.draggingWindow)

    // --- [INITIALIZATION]

    public init(location: CGPoint, scale: Double = 1, seed: Int32 = 0, shape: Shape? = nil, draggingFrame: CGRect? = nil) {
        self.location = location
        self.scale = scale
        self.seed = seed
        self.shape = shape
        self.draggingFrame = draggingFrame
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class CursorController: Sendable {
    // --- [PROPERTIES]

    private let locate: @Sendable () -> CGPoint?
    private let read: @Sendable (CGRect?) async -> DesktopCursor?
    private let move: @Sendable (CGPoint) throws(DomainError<WindowServerReason>) -> Void

    // --- [INITIALIZATION]

    public convenience init(connection: ServerConnection) {
        self.init(
            cursorLocation: { connection.withQueryConnection(readCursorLocation) },
            current: { draggingFrame in await SkyLightCursorCache.shared.current(connection: connection, draggingFrame: draggingFrame) },
            warp: { location throws(DomainError<WindowServerReason>) in
                let status: CGError = if #_hasSymbol(SLSWarpCursorPosition) { SLSWarpCursorPosition(connection.sharedConnectionID, location) } else { .notImplemented }
                try DomainError<WindowServerReason>.check(status, subject: "SLSWarpCursorPosition")
            })
    }

    package init(
        cursorLocation: @escaping @Sendable () -> CGPoint?, current: @escaping @Sendable (CGRect?) async -> DesktopCursor?,
        warp: @escaping @Sendable (CGPoint) throws(DomainError<WindowServerReason>) -> Void
    ) {
        self.locate = cursorLocation
        self.read = current
        self.move = warp
    }

    // --- [READS]

    public func cursorLocation() -> CGPoint? { locate() }

    public func currentCursor(windows: [WindowRecord] = []) async -> DesktopCursor? { await read(draggingFrame(in: windows)) }

    public func draggingFrame(in windows: [WindowRecord]) -> CGRect? {
        windows.first(where: { window in window.level == DesktopCursor.draggingWindowLevel && window.alpha > 0 && !window.bounds.isEmpty })?.bounds
    }

    // --- [WRITES]

    public func warp(to location: CGPoint) throws(DomainError<WindowServerReason>) { try move(location) }
}

private actor SkyLightCursorCache {
    // --- [IMAGE_READS]

    private enum Image {
        case global
        case core(Int32)
        case system(Int32)

        func read(connectionID id: Int32) -> (bytes: [UInt8], hotSpot: CGPoint, size: CGSize)? {
            var (size, bounds, hotSpot, frames, duration): (Int32, CGRect, CGPoint, Int32, Int32) = (0, .zero, .zero, 0, 0)
            let sized: CGError =
                switch self {
                case .global: if #_hasSymbol(unsafe SLSGetGlobalCursorDataSize) { unsafe SLSGetGlobalCursorDataSize(id, &size) } else { .notImplemented }
                case .core(let type): if #_hasSymbol(unsafe CoreCursorGetDataSize) { unsafe CoreCursorGetDataSize(id, type, &size) } else { .notImplemented }
                case .system(let cursor): if #_hasSymbol(unsafe SLSGetSystemDefinedCursorDataSize) { unsafe SLSGetSystemDefinedCursorDataSize(id, cursor, &size) } else { .notImplemented }
                }
            let bytes = (sized == .success && size > 0 ? size : nil).map { capacity in
                unsafe [UInt8](unsafeUninitializedCapacity: Int(capacity)) { buffer, count in
                    var length = capacity
                    let read: CGError =
                        switch self {
                        case .global:
                            if #_hasSymbol(unsafe SLSGetGlobalCursorData) {
                                unsafe SLSGetGlobalCursorData(id, buffer.baseAddress, &length, nil, &bounds, &hotSpot, nil, nil, nil)
                            } else {
                                .notImplemented
                            }
                        case .core(let type):
                            if #_hasSymbol(unsafe CoreCursorGetData) {
                                unsafe CoreCursorGetData(id, type, buffer.baseAddress, &length, nil, &bounds.size, &hotSpot, nil, nil, nil, &frames, &duration)
                            } else {
                                .notImplemented
                            }
                        case .system(let cursor):
                            if #_hasSymbol(unsafe SLSGetSystemDefinedCursorData) {
                                unsafe SLSGetSystemDefinedCursorData(id, cursor, buffer.baseAddress, &length, nil, &bounds, &hotSpot, nil, nil, nil)
                            } else {
                                .notImplemented
                            }
                        }
                    count = read == .success && length <= capacity ? Int(max(length, 0)) : 0
                }
            }
            return bytes.flatMap { bytes in bytes.isEmpty ? nil : (bytes, hotSpot, bounds.size) }
        }
    }

    // --- [CACHE]

    static let shared = SkyLightCursorCache()

    private let queue = DispatchSerialQueue(label: String(reflecting: SkyLightCursorCache.self))
    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    private var table: Task<[String: String], Never>?

    func current(connection: ServerConnection, draggingFrame: CGRect?) async -> DesktopCursor? {
        let names = await warmUp(connection: connection)
        return connection.withQueryConnection { id in
            guard let location = readCursorLocation(connectionID: id) else { return nil }
            var scale: Float = 1
            let scaled: CGError = if #_hasSymbol(unsafe SLSGetCursorScale) { unsafe SLSGetCursorScale(id, &scale) } else { .notImplemented }
            let seed: Int32 = if #_hasSymbol(SLSCurrentCursorSeed) { SLSCurrentCursorSeed() } else { 0 }
            let shape: DesktopCursor.Shape? =
                if names.isEmpty { nil } else {
                    Image.global.read(connectionID: id).map { image in
                        let digest = Self.digest(image.bytes)
                        return names[digest].map(DesktopCursor.Shape.system(name:))
                            ?? .custom(digest: digest, hotSpot: image.hotSpot, size: CGSize(width: image.size.width.rounded(), height: image.size.height.rounded()))
                    }
                }
            return DesktopCursor(location: location, scale: scaled == .success && scale > 0 ? Double(scale) : 1, seed: seed, shape: shape, draggingFrame: draggingFrame)
        }
    }

    private func warmUp(connection: ServerConnection) async -> [String: String] {
        let task = table ?? Task { await Self.systemCursorNames(connection: connection) }
        table = task
        let names = await task.value
        if names.isEmpty, table == task { table = nil }
        return names
    }

    // --- [SYSTEM_CURSORS]

    private static let consecutiveUnknownCursorLimit = 8

    private static func systemCursorNames(connection: ServerConnection) async -> [String: String] {
        let coreEntries = await MainActor.run {
            systemCursorTable.compactMap { entry in (entry.cursor as AnyObject).coreCursorType.flatMap { type in Int32(exactly: type) }.map { type in (name: entry.name, coreType: type) } }
        }
        let corePairs: [(String, String)] = coreEntries.compactMap { entry in
            connection.withQueryConnection { id in Image.core(entry.coreType).read(connectionID: id) }.map { image in (digest(image.bytes), entry.name) }
        }
        let systemPairs = sequence(state: (cursorID: Int32.zero, unknownCount: 0)) { state -> (String, String)?? in
            guard state.unknownCount < consecutiveUnknownCursorLimit, state.cursorID < Int32.max else { return nil }
            let cursorID = state.cursorID
            state.cursorID += 1
            let name: String? = if #_hasSymbol(unsafe SLSCursorNameForSystemCursor) { unsafe SLSCursorNameForSystemCursor(cursorID).map { unsafe String(cString: $0) } } else { nil }
            let image = connection.withQueryConnection { id in Image.system(cursorID).read(connectionID: id) }
            state.unknownCount = name == nil && image == nil ? state.unknownCount + 1 : 0
            let pair: (String, String)? =
                switch (name, image) {
                case (let name?, let image?): (digest(image.bytes), name)
                case (nil, _), (_, nil): nil
                }
            return .some(pair)
        }.compactMap(\.self)
        return Dictionary(corePairs + systemPairs, uniquingKeysWith: { first, _ in first })
    }

    private static func digest(_ bytes: [UInt8]) -> String { Hex.encode(SHA256.hash(data: bytes)) }

    @MainActor private static let systemCursorTable: [(name: String, cursor: NSCursor)] = [
        ("arrow", .arrow), ("IBeam", .iBeam), ("crosshair", .crosshair), ("closedHand", .closedHand), ("openHand", .openHand), ("pointingHand", .pointingHand), ("zoomIn", .zoomIn),
        ("zoomOut", .zoomOut), ("disappearingItem", .disappearingItem), ("IBeamCursorForVerticalLayout", .iBeamCursorForVerticalLayout), ("operationNotAllowed", .operationNotAllowed),
        ("dragLink", .dragLink), ("dragCopy", .dragCopy), ("contextualMenu", .contextualMenu), ("resizeLeft", .columnResize(directions: .left)), ("resizeRight", .columnResize(directions: .right)),
        ("resizeLeftRight", .columnResize), ("resizeUp", .rowResize(directions: .up)), ("resizeDown", .rowResize(directions: .down)), ("resizeUpDown", .rowResize),
        ("frameResizeUpDown", .frameResize(position: .top, directions: .all)), ("frameResizeLeftRight", .frameResize(position: .left, directions: .all)),
        ("frameResizeDiagonalDown", .frameResize(position: .topLeft, directions: .all)), ("frameResizeDiagonalUp", .frameResize(position: .topRight, directions: .all))
    ]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func readCursorLocation(connectionID: Int32) -> CGPoint? {
    var location = CGPoint.zero
    let status: CGError = if #_hasSymbol(unsafe SLSGetCurrentCursorLocation) { unsafe SLSGetCurrentCursorLocation(connectionID, &location) } else { .notImplemented }
    return status == .success ? location : CGEvent(source: nil)?.location
}
