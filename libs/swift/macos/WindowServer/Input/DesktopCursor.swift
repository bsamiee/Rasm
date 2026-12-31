internal import Algorithms
internal import AppKit
public import CasePaths
public import CoreGraphics
internal import CryptoKit
internal import Dispatch
internal import Encoding
internal import Foundation
public import IdentifiedCollections
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

public struct DesktopCursor: Hashable, Sendable {
    @CasePathable @TaggedCodable public enum Shape: Hashable, Sendable {
        case system(name: String)
        case custom(digest: String, hotSpot: CGPoint, size: CGSize)
    }

    public static let draggingWindowLevel: Int32 = CGWindowLevelForKey(.draggingWindow)

    public let location: CGPoint
    public internal(set) var scale: Double = 1
    public internal(set) var seed: Int32 = 0
    public internal(set) var shape: Shape?
    public internal(set) var draggingFrame: CGRect?

    public static func draggedFrame(in windows: some Sequence<WindowRecord>) -> CGRect? {
        windows.first { window in window.level == draggingWindowLevel && window.alpha > 0 && !window.bounds.isEmpty }?.bounds
    }

    public static func warp(to point: CGPoint) throws(WindowServerError) {
        try WindowServerError.check(CGWarpMouseCursorPosition(point))
        try WindowServerError.check(CGAssociateMouseAndMouseCursorPosition(1))
    }
}

private enum CursorImage {
    case global
    case core(Int32)
    case system(Int32)

    func read(connectionID id: Int32) -> (digest: SHA256.Digest, hotSpot: CGPoint, size: CGSize)? {
        var (capacity, bounds, hotSpot, frames, duration): (Int32, CGRect, CGPoint, Int32, Int32) = (0, .zero, .zero, 0, 0)
        let sized: CGError? =
            switch self {
            case .global: unsafe SLSGetGlobalCursorDataSize?(id, &capacity)
            case .core(let type): unsafe CoreCursorGetDataSize?(id, type, &capacity)
            case .system(let cursor): unsafe SLSGetSystemDefinedCursorDataSize?(id, cursor, &capacity)
            }
        return switch (sized, capacity) {
        case (.success?, 1...):
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Int(capacity)) { buffer in
                var length = capacity
                let status: CGError? =
                    switch self {
                    case .global: unsafe SLSGetGlobalCursorData?(id, buffer.baseAddress, &length, nil, &bounds, &hotSpot, nil, nil, nil)
                    case .core(let type): unsafe CoreCursorGetData?(id, type, buffer.baseAddress, &length, nil, &bounds.size, &hotSpot, nil, nil, nil, &frames, &duration)
                    case .system(let cursor): unsafe SLSGetSystemDefinedCursorData?(id, cursor, buffer.baseAddress, &length, nil, &bounds, &hotSpot, nil, nil, nil)
                    }
                return switch (status, length) {
                case (.success?, 1...capacity):
                    (unsafe SHA256.hash(bytes: buffer.extracting(0..<Int(length)).span.bytes), hotSpot, CGSize(width: bounds.width.rounded(), height: bounds.height.rounded()))
                default: nil
                }
            }
        default: nil
        }
    }
}

private actor SystemCursors {
    static let shared = SystemCursors()

    private static let consecutiveUnknownLimit = 8

    @MainActor private static let appearance = NSWorkspace.shared.notificationCenter.addObserver(of: NSWorkspace.shared, for: .accessibilityDisplayOptionsDidChange) { _ in
        Task { await SystemCursors.shared.invalidate() }
    }

    private static let types = Task<[(String, Int32)], Never> { @MainActor in
        _ = appearance
        let cursors: [(String, NSCursor)] = [
            ("arrow", .arrow), ("IBeam", .iBeam), ("crosshair", .crosshair), ("closedHand", .closedHand), ("openHand", .openHand), ("pointingHand", .pointingHand), ("zoomIn", .zoomIn),
            ("zoomOut", .zoomOut), ("disappearingItem", .disappearingItem), ("IBeamCursorForVerticalLayout", .iBeamCursorForVerticalLayout), ("operationNotAllowed", .operationNotAllowed),
            ("dragLink", .dragLink), ("dragCopy", .dragCopy), ("contextualMenu", .contextualMenu), ("resizeLeft", .columnResize(directions: .left)), ("resizeRight", .columnResize(directions: .right)),
            ("resizeLeftRight", .columnResize), ("resizeUp", .rowResize(directions: .up)), ("resizeDown", .rowResize(directions: .down)), ("resizeUpDown", .rowResize),
            ("frameResizeUpDown", .frameResize(position: .top, directions: .all)), ("frameResizeLeftRight", .frameResize(position: .left, directions: .all)),
            ("frameResizeDiagonalDown", .frameResize(position: .topLeft, directions: .all)), ("frameResizeDiagonalUp", .frameResize(position: .topRight, directions: .all))
        ]
        return cursors.compactMap { name, cursor in
            var value = 0
            return unsafe coreCursorType(of: cursor, into: &value) ? Int32(exactly: value).map { (name, $0) } : nil
        }
    }

    private let queue = DispatchSerialQueue(label: String(reflecting: SystemCursors.self))
    private var table: (scale: Double, names: [SHA256.Digest: String], last: (seed: Int32, shape: DesktopCursor.Shape)?)?

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    private func invalidate() { table = nil }

    func current(connection: ServerConnection, draggingFrame: CGRect?) async -> DesktopCursor? {
        let typed = await Self.types.value
        return try? connection.withQueryConnection { id in
            var multiplier: Float = 1
            let scaled = unsafe SLSGetCursorScale?(id, &multiplier)
            let scale = scaled == .success && multiplier.isFinite && multiplier > 0 ? Double(multiplier) : 1
            table =
                switch table {
                case let cached? where cached.scale == scale && !cached.names.isEmpty: cached
                default: (scale, Self.names(typed, on: id), nil)
                }
            return (CGEvent(source: nil)?.location).map { location in
                let seed = SLSCurrentCursorSeed?()
                let known = table?.last.flatMap { last in last.seed == seed ? last.shape : nil }
                let shape: DesktopCursor.Shape? =
                    known
                    ?? CursorImage.global.read(connectionID: id).flatMap { image in
                        switch SLSCurrentCursorSeed?() {
                        case seed: table?.names[image.digest].map(DesktopCursor.Shape.system(name:)) ?? .custom(digest: image.digest.hexEncodedString(), hotSpot: image.hotSpot, size: image.size)
                        default: nil
                        }
                    }
                table?.last = seed.flatMap { seed in shape.map { shape in (seed, shape) } }
                return DesktopCursor(location: location, scale: scale, seed: seed ?? 0, shape: shape, draggingFrame: draggingFrame)
            }
        }
    }

    private static func names(_ typed: [(String, Int32)], on id: Int32) -> [SHA256.Digest: String] {
        let appKit = typed.lazy.compactMap { name, type in CursorImage.core(type).read(connectionID: id).map { image in (image.digest, name) } }
        switch unsafe SLSCursorNameForSystemCursor {
        case nil: return Dictionary(appKit, uniquingKeysWith: { first, _ in first })
        case let cursorName?:
            let defined = sequence(state: (cursor: Int64.zero, misses: 0)) { state -> (SHA256.Digest, String)?? in
                Int32(exactly: state.cursor).flatMap { cursor in
                    let name = unsafe cursorName(cursor).map { unsafe String(cString: $0) }
                    let named = name.flatMap { name in CursorImage.system(cursor).read(connectionID: id).map { image in (image.digest, name) } }
                    state.cursor += 1
                    state.misses = named.map { _ in 0 } ?? state.misses + 1
                    return switch state.misses {
                    case ..<consecutiveUnknownLimit: .some(named)
                    default: nil
                    }
                }
            }.lazy.compactMap(\.self)
            return Dictionary(chain(appKit, defined), uniquingKeysWith: { first, _ in first })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func desktopCursor(among windows: IdentifiedArrayOf<WindowRecord>? = nil) async -> DesktopCursor? {
        await desktopCursor(dragging: DesktopCursor.draggedFrame(in: windows ?? (try? self.windows(reading: [])) ?? []))
    }

    public func desktopCursor(dragging frame: CGRect?) async -> DesktopCursor? { await SystemCursors.shared.current(connection: self, draggingFrame: frame) }
}
