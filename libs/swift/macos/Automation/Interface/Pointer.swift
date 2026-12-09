import AppKit
import CoreGraphics
import CryptoKit
import Encoding
import SPI.AppKit
import SPI.HIServices
import SPI.SkyLight
import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

struct Pointer: Encodable, Equatable, Sendable {
    enum Cursor: Encodable, Equatable, Sendable {
        private enum CodingKeys: CodingKey {
            case name, digest, hotSpot, size
        }

        case system(name: String)
        case custom(digest: String, hotSpot: CGPoint, size: CGSize)

        func encode(to encoder: any Encoder) throws {
            switch self {
                case .system(let name):
                    var fields = try encoder.encodeTag("system", keyedBy: CodingKeys.self)
                    try fields.encode(name, forKey: .name)
                case .custom(let digest, let hotSpot, let size):
                    var fields = try encoder.encodeTag("custom", keyedBy: CodingKeys.self)
                    try fields.encode(digest, forKey: .digest)
                    try fields.encode(hotSpot, forKey: .hotSpot)
                    try fields.encode(size, forKey: .size)
            }
        }
    }

    private struct Catalog {
        var shown: (seed: Int32, cursor: Cursor)?
        var names: [Float?: [SHA256.Digest: String]] = [:]
    }

    let cursor: Cursor?
    let draggingFrame: CGRect?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pointer {
    private static let catalog: Mutex<Catalog> = Mutex(Catalog())

    init?(of application: NSRunningApplication, windows: [InstanceState.Window]) throws(AutomationError) {
        let cursor: Cursor? = application.isActive ? try Self.cursor(over: windows) : nil
        let draggingFrame: CGRect? = windows.first { row in row.layer == CGWindowLevelForKey(.draggingWindow) && row.onScreen }?.frame
        guard cursor != nil || draggingFrame != nil else { return nil }
        self.init(cursor: cursor, draggingFrame: draggingFrame)
    }

    private static func cursor(over windows: [InstanceState.Window]) throws(AutomationError) -> Cursor? {
        let connection: SLSConnectionID = SLSMainConnectionID()
        var screen: CGPoint = .zero
        guard unsafe SLSGetCurrentCursorLocation(connection, &screen) == .success else { return nil }
        guard let hit = try WindowServerConnection.window(at: screen), windows.contains(where: { row in row.number == hit.number }) else { return nil }
        let seed: Int32 = SLSCurrentCursorSeed()
        if let shown = catalog.withLock({ held in held.shown }), shown.seed == seed { return shown.cursor }
        guard
            let image = unsafe readImage(
                dataSize: { length in unsafe SLSGetGlobalCursorDataSize(connection, &length) },
                data: { bytes, length, bounds, hotSpot in unsafe SLSGetGlobalCursorData(connection, bytes, &length, nil, &bounds, &hotSpot, nil, nil, nil) },
            ),
            SLSCurrentCursorSeed() == seed
        else { return nil }
        var scale: Float = 0
        let scaled: Float? = unsafe SLSGetCursorScale(connection, &scale) == .success ? scale : nil
        let names: [SHA256.Digest: String] = catalog.withLock { held in held.names[scaled] } ?? cursorNames()
        let cursor: Cursor = names[image.digest].map(Cursor.system(name:)) ?? .custom(digest: Data(image.digest).base64EncodedString(), hotSpot: image.hotSpot, size: image.size)
        catalog.withLock { held in
            held.names[scaled] = names
            held.shown = (seed, cursor)
        }
        return cursor
    }

    static func cursorNames() -> [SHA256.Digest: String] {
        let connection: SLSConnectionID = SLSMainConnectionID()
        let types: [Int32: String] = Thread.isMainThread ? MainActor.assumeIsolated(collectAppKitCursorTypes) : DispatchQueue.main.sync { MainActor.assumeIsolated(collectAppKitCursorTypes) }
        let core: [(digest: SHA256.Digest, name: String?)] = types.compactMap { type, name in
            unsafe readImage(
                dataSize: { length in unsafe CoreCursorGetDataSize(connection, type, &length) },
                data: { bytes, length, bounds, hotSpot in
                    var frames: Int32 = 0
                    var duration: Int32 = 0
                    return unsafe CoreCursorGetData(connection, type, bytes, &length, nil, &bounds.size, &hotSpot, nil, nil, nil, &frames, &duration)
                },
            ).map { image -> (digest: SHA256.Digest, name: String?) in (image.digest, name) }
        }
        let system: [(digest: SHA256.Digest, name: String?)] = sequence(state: Int32(0)) { (id: inout Int32) -> (id: Int32, name: String?)? in
            defer { id += 1 }
            return unsafe SLSCursorNameForSystemCursor(id).map { name in (id, unsafe String(validatingCString: name)) }
        }.compactMap { id, name in
            unsafe readImage(
                dataSize: { length in unsafe SLSGetSystemDefinedCursorDataSize(connection, id, &length) },
                data: { bytes, length, bounds, hotSpot in unsafe SLSGetSystemDefinedCursorData(connection, id, bytes, &length, nil, &bounds, &hotSpot, nil, nil, nil) },
            ).map { image -> (digest: SHA256.Digest, name: String?) in (image.digest, name) }
        }
        return [core, system].reduce(into: [SHA256.Digest: String]()) { (named: inout [SHA256.Digest: String], path: [(digest: SHA256.Digest, name: String?)]) in
            let resolved: [SHA256.Digest: String] = Dictionary(grouping: path, by: \.digest).compactMapValues { (held: [(digest: SHA256.Digest, name: String?)]) -> String? in
                held.compactMap(\.name).min { first, second in (first.count, first) < (second.count, second) }
            }
            named.merge(resolved) { (ranked: String, _: String) -> String in ranked }
        }
    }

    @MainActor
    private static func collectAppKitCursorTypes() -> [Int32: String] {
        var count: UInt32 = 0
        let properties: UnsafeMutablePointer<objc_property_t>? = unsafe class_copyPropertyList(object_getClass(NSCursor.self), &count)
        defer { unsafe free(properties) }
        let encoding: String = "@\"\(NSStringFromClass(NSCursor.self))\""
        let getters: [(name: String, cursor: NSCursor?)] = unsafe UnsafeMutableBufferPointer(start: properties, count: Int(count)).compactMap { property -> (name: String, cursor: NSCursor?)? in
            let type: UnsafeMutablePointer<CChar>? = unsafe property_copyAttributeValue(property, "T")
            let getter: UnsafeMutablePointer<CChar>? = unsafe property_copyAttributeValue(property, "G")
            defer {
                unsafe free(type)
                unsafe free(getter)
            }
            let selector: Selector = unsafe getter.map { name in unsafe sel_registerName(name) } ?? sel_registerName(property_getName(property))
            guard unsafe type.map({ encoded in unsafe String(cString: encoded) }) == encoding, selector != #selector(getter: NSCursor.current) else { return nil }
            return unsafe (NSStringFromSelector(selector), NSCursor.perform(selector)?.takeUnretainedValue() as? NSCursor)
        }
        let columnResizes: [(name: String, cursor: NSCursor?)] = NSHorizontalDirection.allCases.map { direction in
            ("\(NSStringFromSelector(#selector(getter: NSCursor.columnResize))) \(direction)", NSCursor.columnResize(directions: NSHorizontalDirection.Set(direction)))
        }
        let rowResizes: [(name: String, cursor: NSCursor?)] = NSVerticalDirection.allCases.map { direction in
            ("\(NSStringFromSelector(#selector(getter: NSCursor.rowResize))) \(direction)", NSCursor.rowResize(directions: NSVerticalDirection.Set(direction)))
        }
        let singleDirections: [(label: String, directions: NSCursor.FrameResizeDirection.Set)] = NSCursor.FrameResizeDirection.allCases.map {
            (direction: NSCursor.FrameResizeDirection) -> (label: String, directions: NSCursor.FrameResizeDirection.Set) in ("\(direction)", NSCursor.FrameResizeDirection.Set(direction))
        }
        let frameDirections: [(label: String, directions: NSCursor.FrameResizeDirection.Set)] =
            singleDirections + [(singleDirections.map(\.label).joined(separator: " "), .all)]
        let frameResizes: [(name: String, cursor: NSCursor?)] = NSCursor.FrameResizePosition.allCases.flatMap { position -> [(name: String, cursor: NSCursor?)] in
            let label: String =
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
            return frameDirections.map { held in
                ("\(NSStringFromSelector(#selector(NSCursor.__frameResize(from:in:)))) \(label) \(held.label)", NSCursor.frameResize(position: position, directions: held.directions))
            }
        }
        return Dictionary(
            (getters + columnResizes + rowResizes + frameResizes).compactMap { entry in
                entry.cursor.flatMap { cursor in Int32(exactly: cursor._coreCursorType()) }.map { type in (type, entry.name) }
            },
            uniquingKeysWith: { first, _ in first },
        )
    }

    private static func readImage(
        dataSize: (inout Int32) -> CGError,
        data: (UnsafeMutableRawPointer?, inout Int32, inout CGRect, inout CGPoint) -> CGError,
    ) -> (digest: SHA256.Digest, hotSpot: CGPoint, size: CGSize)? {
        var length: Int32 = 0
        guard dataSize(&length) == .success, length > 0 else { return nil }
        var bytes = Data(count: Int(length))
        var bounds: CGRect = .zero
        var hotSpot: CGPoint = .zero
        let answer: CGError = unsafe bytes.withUnsafeMutableBytes { buffer in unsafe data(buffer.baseAddress, &length, &bounds, &hotSpot) }
        guard answer == .success, length > 0 else { return nil }
        return (SHA256.hash(data: bytes.prefix(Int(length))), hotSpot, bounds.size)
    }
}
