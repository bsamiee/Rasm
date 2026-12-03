import AppKit
import CAutomation
import CoreGraphics
import CryptoKit
import Encoding
import SPI
import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

struct Pointer: Encodable, Equatable, Sendable {
    enum Cursor: CaseTagged, Equatable, Sendable {
        struct Image: Sendable {
            enum Source: Sendable {
                case global
                case system(Int32)
                case core(Int32)
            }

            let data: Data
            let hotSpot: CGPoint
            let size: CGSize
        }

        case system(name: String)
        case custom(digest: String, hotSpot: CGPoint, size: CGSize)
    }

    let cursor: Cursor?
    let draggingFrame: CGRect?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pointer {
    private static let shown: Mutex<(seed: Int32, cursor: Cursor)?> = Mutex(nil)

    init?(of application: NSRunningApplication, windows: [InstanceState.Window]) {
        let owned: Bool =
            application.isActive
            && CGEvent(source: nil).map { event in
                let hit = findWindow(on: mainConnection(), at: event.location)
                return hit.error == .success && windows.contains { row in row.number == hit.window }
            } ?? false
        let cursor: Cursor? =
            owned
            ? Self.shown.withLock { shown -> Cursor? in
                let seed: Int32 = currentCursorSeed()
                guard shown?.seed != seed else { return shown?.cursor }
                guard let image = Cursor.Image(.global), currentCursorSeed() == seed else { return nil }
                shown = (seed: seed, cursor: Cursor(image))
                return shown?.cursor
            } : nil
        let draggingFrame: CGRect? = windows.first { row in row.layer == CGWindowLevelForKey(.draggingWindow) && row.onScreen }?.frame
        guard cursor != nil || draggingFrame != nil else { return nil }
        self.init(cursor: cursor, draggingFrame: draggingFrame)
    }
}

extension Pointer.Cursor {
    private static let catalogs: Mutex<[Float?: [SHA256.Digest: String]]> = Mutex([:])

    init(_ image: Image) {
        let scaleRead = cursorScale(on: mainConnection())
        let scaled: Float? = scaleRead.error == .success ? scaleRead.scale : nil
        let names: [SHA256.Digest: String] = Self.catalogs.withLock { catalogs in
            if let built = catalogs[scaled] { return built }
            var named: [(name: String, cursor: NSCursor)] = []
            enumerateStandardCursors { name, cursor in named.append((name, cursor)) }
            let columns: [(name: String, cursor: NSCursor)] = NSHorizontalDirection.allCases.map { direction in
                ("\(NSStringFromSelector(#selector(getter: NSCursor.columnResize))) \(direction)", NSCursor.columnResize(directions: NSHorizontalDirection.Set(direction)))
            }
            let rows: [(name: String, cursor: NSCursor)] = NSVerticalDirection.allCases.map { direction in
                ("\(NSStringFromSelector(#selector(getter: NSCursor.rowResize))) \(direction)", NSCursor.rowResize(directions: NSVerticalDirection.Set(direction)))
            }
            let directions: [[NSCursor.FrameResizeDirection]] = NSCursor.FrameResizeDirection.allCases.map { [$0] } + [NSCursor.FrameResizeDirection.allCases]
            let frames: [(name: String, cursor: NSCursor)] = NSCursor.FrameResizePosition.allCases.flatMap { position in
                let edge: String =
                    switch position {
                        case .top: "top"
                        case .left: "left"
                        case .bottom: "bottom"
                        case .right: "right"
                        case .topLeft: "topLeft"
                        case .topRight: "topRight"
                        case .bottomLeft: "bottomLeft"
                        case .bottomRight: "bottomRight"
                    }
                return directions.map { set in
                    let resized = NSCursor.FrameResizeDirection.Set(set.map(NSCursor.FrameResizeDirection.Set.init))
                    let words: [String] = ["frameResizeCursor", edge] + set.map { "\($0)" }
                    return (words.joined(separator: " "), NSCursor.frameResize(position: position, directions: resized))
                }
            }
            let members: [(name: String, cursor: NSCursor)] = named + columns + rows + frames
            let types: [Int: (order: Int, name: String)] = Dictionary(
                members.enumerated()
                    .map { order, member in (member.cursor.coreCursorType(), (order: order, name: member.name)) }
                    .filter { type, _ in type != NSNotFound },
                uniquingKeysWith: { first, _ in first },
            )
            let appKit: [SHA256.Digest: (order: Int, name: String)] = Dictionary(
                types.compactMap { type, member in Image(.core(Int32(type))).map { image in (SHA256.hash(data: image.data), member) } },
                uniquingKeysWith: { one, other in one.order < other.order ? one : other },
            )
            let system: [SHA256.Digest: String?] = Dictionary(
                (Int32(0)...).lazy
                    .map { id in systemCursorName(for: id).map { name in (id: id, name: name) } }
                    .prefix { cursor in cursor != nil }
                    .compactMap(\.self)
                    .compactMap { cursor in Image(.system(cursor.id)).map { image in (SHA256.hash(data: image.data), cursor.name) } },
                uniquingKeysWith: { _, _ in nil },
            )
            let built: [SHA256.Digest: String] = system.compactMapValues(\.self).merging(appKit.mapValues(\.name)) { _, named in named }
            catalogs[scaled] = built
            return built
        }
        let digest: SHA256.Digest = SHA256.hash(data: image.data)
        self = names[digest].map(Self.system(name:)) ?? .custom(digest: Data(digest).base64EncodedString(), hotSpot: image.hotSpot, size: image.size)
    }
}

extension Pointer.Cursor.Image {
    init?(_ source: Source) {
        let (kind, identifier): (CursorSourceKind, Int32) =
            switch source {
                case .global: (.global, 0)
                case .system(let id): (.system, id)
                case .core(let type): (.core, type)
            }
        var image: Self?
        guard readCursorData(on: mainConnection(), kind: kind, identifier: identifier, handler: { data, hotSpot, size in image = Self(data: data, hotSpot: hotSpot, size: size) }), let image else {
            return nil
        }
        self = image
    }
}
