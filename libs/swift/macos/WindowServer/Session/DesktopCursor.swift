public import Errors
internal import AppKit
public import CasePaths
public import CoreGraphics
internal import CryptoKit
internal import Dispatch
public import Encoding
internal import PrivateSPI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol CoreCursorTyped { @objc(_coreCursorType) var coreCursorType: Int { get } }

private enum CursorImage {
    case global
    case core(Int32)
    case system(Int32)

    // --- [READS]

    func read(connectionID id: Int32) -> (digest: SHA256.Digest, hotSpot: CGPoint, size: CGSize)? {
        var (capacity, length, bounds, hotSpot, frames, duration): (Int32, Int32, CGRect, CGPoint, Int32, Int32) = (0, 0, .zero, .zero, 0, 0)
        let sized: CGError? =
            switch self {
            case .global: unsafe SLSGetGlobalCursorDataSize?(id, &capacity)
            case .core(let type): unsafe CoreCursorGetDataSize?(id, type, &capacity)
            case .system(let cursor): unsafe SLSGetSystemDefinedCursorDataSize?(id, cursor, &capacity)
            }
        let bytes: [UInt8] =
            sized == .success && capacity > 0
            ? unsafe [UInt8](unsafeUninitializedCapacity: Int(capacity)) { buffer, count in
                length = capacity
                let status: CGError? =
                    switch self {
                    case .global: unsafe SLSGetGlobalCursorData?(id, buffer.baseAddress, &length, nil, &bounds, &hotSpot, nil, nil, nil)
                    case .core(let type): unsafe CoreCursorGetData?(id, type, buffer.baseAddress, &length, nil, &bounds.size, &hotSpot, nil, nil, nil, &frames, &duration)
                    case .system(let cursor): unsafe SLSGetSystemDefinedCursorData?(id, cursor, buffer.baseAddress, &length, nil, &bounds, &hotSpot, nil, nil, nil)
                    }
                count = status == .success && (1...capacity).contains(length) ? Int(length) : 0
            } : []
        return bytes.isEmpty ? nil : (SHA256.hash(data: bytes), hotSpot, CGSize(width: bounds.width.rounded(), height: bounds.height.rounded()))
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct DesktopCursor: Hashable, Sendable {
    // --- [SHAPE]

    @CasePathable @TaggedCodable public enum Shape: Hashable, Sendable {
        case system(name: String)
        case custom(digest: String, hotSpot: CGPoint, size: CGSize)
    }

    // --- [STATE]

    public static let draggingWindowLevel: Int32 = CGWindowLevelForKey(.draggingWindow)

    public let location: CGPoint
    public internal(set) var scale: Double = 1
    public internal(set) var seed: Int32 = 0
    public internal(set) var shape: Shape?
    public internal(set) var draggingFrame: CGRect?
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct CursorController: Sendable {
    // --- [READS]

    public let cursorLocation: @Sendable () -> CGPoint?
    let current: @Sendable (CGRect?) async -> DesktopCursor?
    let warp: @Sendable (CGPoint) throws(DomainError<WindowServerReason>) -> Void

    public func currentCursor(windows: [WindowRecord] = []) async -> DesktopCursor? {
        await current(windows.first { window in window.level == DesktopCursor.draggingWindowLevel && window.alpha > 0 && !window.bounds.isEmpty }?.bounds)
    }

    // --- [WRITES]

    public func warp(to location: CGPoint) throws(DomainError<WindowServerReason>) { try warp(location) }
}

extension CursorController {
    public init(connection: ServerConnection) {
        self.init(
            cursorLocation: { connection.withQueryConnection(readCursorLocation) },
            current: { draggingFrame in await SystemCursors.shared.current(connection: connection, draggingFrame: draggingFrame) },
            warp: { location throws(DomainError<WindowServerReason>) in
                try DomainError<WindowServerReason>.check(SLSWarpCursorPosition?(connection.sharedConnectionID, location) ?? .notImplemented, subject: "SLSWarpCursorPosition")
            })
    }
}

private actor SystemCursors {
    // --- [EXECUTION]

    static let shared = SystemCursors()

    private let queue = DispatchSerialQueue(label: String(reflecting: SystemCursors.self))
    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    // --- [READS]

    private var table: Task<[SHA256.Digest: String]?, Never>?

    func current(connection: ServerConnection, draggingFrame: CGRect?) async -> DesktopCursor? {
        let pending = table ?? Task { await Self.names(connection: connection) }
        table = pending
        let names = await pending.value
        table = names == nil && table == pending ? nil : table
        return connection.withQueryConnection { id in
            readCursorLocation(connectionID: id).map { location in
                var scale: Float = 1
                let scaled = unsafe SLSGetCursorScale?(id, &scale)
                let shape: DesktopCursor.Shape? = names.flatMap { names in
                    CursorImage.global.read(connectionID: id).map { image in
                        names[image.digest].map(DesktopCursor.Shape.system(name:)) ?? .custom(digest: Hex.encode(image.digest), hotSpot: image.hotSpot, size: image.size)
                    }
                }
                return DesktopCursor(location: location, scale: scaled == .success && scale > 0 ? Double(scale) : 1, seed: SLSCurrentCursorSeed?() ?? 0, shape: shape, draggingFrame: draggingFrame)
            }
        }
    }

    // --- [SYSTEM_CURSORS]

    private static let consecutiveUnknownLimit = 8

    @MainActor private static let appKitCursors: [(name: String, cursor: NSCursor)] = [
        ("arrow", .arrow), ("IBeam", .iBeam), ("crosshair", .crosshair), ("closedHand", .closedHand), ("openHand", .openHand), ("pointingHand", .pointingHand), ("zoomIn", .zoomIn),
        ("zoomOut", .zoomOut), ("disappearingItem", .disappearingItem), ("IBeamCursorForVerticalLayout", .iBeamCursorForVerticalLayout), ("operationNotAllowed", .operationNotAllowed),
        ("dragLink", .dragLink), ("dragCopy", .dragCopy), ("contextualMenu", .contextualMenu), ("resizeLeft", .columnResize(directions: .left)), ("resizeRight", .columnResize(directions: .right)),
        ("resizeLeftRight", .columnResize), ("resizeUp", .rowResize(directions: .up)), ("resizeDown", .rowResize(directions: .down)), ("resizeUpDown", .rowResize),
        ("frameResizeUpDown", .frameResize(position: .top, directions: .all)), ("frameResizeLeftRight", .frameResize(position: .left, directions: .all)),
        ("frameResizeDiagonalDown", .frameResize(position: .topLeft, directions: .all)), ("frameResizeDiagonalUp", .frameResize(position: .topRight, directions: .all))
    ]

    private static func names(connection: ServerConnection) async -> [SHA256.Digest: String]? {
        let typed: [(name: String, type: Int32)] = await MainActor.run {
            appKitCursors.compactMap { name, cursor in (cursor as AnyObject).coreCursorType.flatMap { type in Int32(exactly: type) }.map { type in (name, type) } }
        }
        let appKit: [(SHA256.Digest, String)] = typed.compactMap { name, type in
            connection.withQueryConnection { id in CursorImage.core(type).read(connectionID: id) }.map { image in (image.digest, name) }
        }
        let defined: [(SHA256.Digest, String)] = sequence(state: (cursor: Int32.zero, misses: 0)) { state -> (SHA256.Digest, String)?? in
            let name: String? = unsafe (SLSCursorNameForSystemCursor?(state.cursor)).map { name in unsafe String(cString: name) }
            let image = connection.withQueryConnection { id in CursorImage.system(state.cursor).read(connectionID: id) }
            let named: (SHA256.Digest, String)? =
                switch (image, name) {
                case let (image?, name?): (image.digest, name)
                case (nil, _), (_, nil): nil
                }
            state = (state.cursor + 1, name == nil && image == nil ? state.misses + 1 : 0)
            return state.misses < consecutiveUnknownLimit ? .some(named) : nil
        }.compactMap(\.self)
        let names = Dictionary(appKit + defined, uniquingKeysWith: { first, _ in first })
        return names.isEmpty ? nil : names
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func readCursorLocation(connectionID id: Int32) -> CGPoint? {
    var location = CGPoint.zero
    return unsafe SLSGetCurrentCursorLocation?(id, &location) == .success ? location : CGEvent(source: nil)?.location
}
