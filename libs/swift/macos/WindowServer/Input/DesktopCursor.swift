internal import Algorithms
internal import AppKit
public import CasePaths
public import CoreGraphics
internal import CryptoKit
internal import Dispatch
internal import Encoding
public import Foundation
public import IdentifiedCollections
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

public struct DesktopCursor: Hashable, Sendable {
    @CasePathable @TaggedCodable public enum Shape: Hashable, Sendable {
        case core(type: Int32)
        case system(id: Int32, name: String)
        case custom(digest: Data, hotSpot: CGPoint, size: CGSize)
    }

    public enum Drag: Sendable {
        case windows(IdentifiedArrayOf<WindowRecord>? = nil, level: CGWindowLevel = DesktopCursor.draggingWindowLevel, minimumAlpha: Float = .zero)
        case frame(CGRect?)
    }

    public static let draggingWindowLevel: CGWindowLevel = CGWindowLevelForKey(.draggingWindow)

    public let location: CGPoint
    public internal(set) var scale: Double = 1
    public internal(set) var seed: Int32 = 0
    public internal(set) var shape: Shape?
    public internal(set) var draggingFrame: CGRect?

    public static func draggedFrame(in windows: some Sequence<WindowRecord>, at level: CGWindowLevel = draggingWindowLevel, minimumAlpha: Float = .zero) -> CGRect? {
        windows.first { window in window.level == level && window.alpha > minimumAlpha && !window.bounds.isEmpty }?.bounds
    }

    public static func warp(to point: CGPoint, associatingMouse: Bool? = true) throws(WindowServerError) {
        try WindowServerError.check(CGWarpMouseCursorPosition(point))
        try WindowServerError.check(associatingMouse.map { CGAssociateMouseAndMouseCursorPosition($0 ? 1 : 0) } ?? .success)
    }
}

private actor SystemCursors {
    static let shared = SystemCursors()

    @MainActor private static let appearance = NSWorkspace.shared.notificationCenter.addObserver(of: NSWorkspace.shared, for: .accessibilityDisplayOptionsDidChange) { _ in
        Task { await SystemCursors.shared.invalidate() }
    }

    @MainActor private static let types: [Int32] = {
        _ = appearance
        let cursors: [@MainActor () -> NSCursor] = [
            { .arrow }, { .iBeam }, { .crosshair }, { .closedHand }, { .openHand }, { .pointingHand }, { .zoomIn }, { .zoomOut }, { .disappearingItem }, { .iBeamCursorForVerticalLayout },
            { .operationNotAllowed }, { .dragLink }, { .dragCopy }, { .contextualMenu }, { .columnResize(directions: .left) }, { .columnResize(directions: .right) }, { .columnResize },
            { .rowResize(directions: .up) }, { .rowResize(directions: .down) }, { .rowResize }, { .frameResize(position: .top, directions: .all) }, { .frameResize(position: .left, directions: .all) },
            { .frameResize(position: .topLeft, directions: .all) }, { .frameResize(position: .topRight, directions: .all) }
        ]
        return cursors.compactMap { cursor in cursor().coreCursorType?.int32Value }
    }()

    private let queue = DispatchSerialQueue(label: String(reflecting: SystemCursors.self))
    private var table: (scale: Double, gap: Int, shapes: [SHA256.Digest: DesktopCursor.Shape], last: (seed: Int32, shape: DesktopCursor.Shape)?)?

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    private func invalidate() { table = nil }

    func current(connection: ServerConnection, draggingFrame: CGRect?) async -> DesktopCursor? {
        let typed = await Self.types
        return try? connection.withQueryConnection { id in
            var multiplier: Float = 1
            let scaled = unsafe SLSConnectionID(id).getCursorScale(&multiplier)
            let scale = scaled == .success && multiplier.isFinite && multiplier > 0 ? Double(multiplier) : 1
            let gap = connection.windowAccess.processes?.policy.consecutiveUnknownCursors ?? 0
            table =
                switch table {
                case let cached? where cached.scale == scale && cached.gap == gap && !cached.shapes.isEmpty: cached
                case .some, nil: (scale, gap, Self.shapes(typed, on: id, gap: gap), nil)
                }
            return (CGEvent(source: nil)?.location).map { location in
                let seed = Self.seed
                let known = table?.last.flatMap { last in last.seed == seed ? last.shape : nil }
                let shape: DesktopCursor.Shape? =
                    known
                    ?? SLSCursorSource.global.image(connectionID: id).flatMap { image in
                        Self.seed == seed ? table?.shapes[image.digest] ?? .custom(digest: Data(image.digest), hotSpot: image.hotSpot, size: image.size) : nil
                    }
                table?.last = seed.flatMap { seed in shape.map { shape in (seed, shape) } }
                return DesktopCursor(location: location, scale: scale, seed: seed ?? 0, shape: shape, draggingFrame: draggingFrame)
            }
        }
    }

    private static var seed: Int32? {
        var seed: Int32 = 0
        return unsafe SLSConnectionID.getCurrentCursorSeed(&seed) == .success ? seed : nil
    }

    private static func shapes(_ typed: [Int32], on id: Int32, gap: Int) -> [SHA256.Digest: DesktopCursor.Shape] {
        let appKit = typed.lazy.compactMap { type in SLSCursorSource.core.image(of: type, connectionID: id).map { image in (image.digest, DesktopCursor.Shape.core(type: type)) } }
        let defined = sequence(state: (indices: (Int32.zero...Int32.max).makeIterator(), misses: 0)) { state -> (SHA256.Digest, DesktopCursor.Shape)?? in
            switch state.indices.next() {
            case let cursor? where state.misses < gap:
                let name = unsafe SLSCursorNameForSystemCursor(cursor).map { unsafe String(cString: $0) }
                let named = name.flatMap { name in SLSCursorSource.system.image(of: cursor, connectionID: id).map { ($0.digest, DesktopCursor.Shape.system(id: cursor, name: name)) } }
                state.misses = named == nil ? state.misses + 1 : 0
                return .some(named)
            case .some, nil: return nil
            }
        }
        return Dictionary(chain(appKit, defined.lazy.compactMap(\.self)), uniquingKeysWith: { first, _ in first })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SLSCursorSource {
    fileprivate func image(of cursor: Int32 = 0, connectionID id: Int32) -> (digest: SHA256.Digest, hotSpot: CGPoint, size: CGSize)? {
        var format = SLSCursorFormat()
        let data = unsafe SLSConnectionID(id).copyCursorData(self, cursor, format: &format) as Data?
        return data.map { data in (SHA256.hash(data: data), format.hot_spot, CGSize(width: format.bounds.width.rounded(), height: format.bounds.height.rounded())) }
    }
}

extension ServerConnection {
    public func desktopCursor(dragging source: DesktopCursor.Drag = .windows()) async -> DesktopCursor? {
        let frame =
            switch source {
            case .frame(let bounds): bounds
            case .windows(let windows, let level, let alpha): DesktopCursor.draggedFrame(in: windows ?? (try? self.windows(reading: [])) ?? [], at: level, minimumAlpha: alpha)
            }
        return await SystemCursors.shared.current(connection: self, draggingFrame: frame)
    }
}
