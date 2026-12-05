package import CoreGraphics
import Foundation
import IOKit
import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

package struct Display: Equatable, Identifiable, Sendable {
    package let id: CGDirectDisplayID
    package let bounds: CGRect
    package let pixelSize: CGSize
    package let scaleFactor: Double
    package let refreshRate: Double?
    package let isMain: Bool
    package let isBuiltIn: Bool
    package let isAsleep: Bool
    package let isOnline: Bool
    package let rotation: Double
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {
    private static let observers = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    private static let reconfigurationCallback: CGDisplayReconfigurationCallBack = { _, _, _ in
        let continuations = observers.withLock { held in Array(held.values) }
        for continuation in continuations { continuation.yield() }
    }

    init(id: CGDirectDisplayID) {
        let bounds = CGDisplayBounds(id)
        let mode = CGDisplayCopyDisplayMode(id)
        let pixelWidth = mode.map { mode in Double(mode.pixelWidth) } ?? Double(CGDisplayPixelsWide(id))
        let pixelHeight = mode.map { mode in Double(mode.pixelHeight) } ?? Double(CGDisplayPixelsHigh(id))
        let rate = mode?.refreshRate ?? 0
        self.init(
            id: id,
            bounds: bounds,
            pixelSize: CGSize(width: pixelWidth, height: pixelHeight),
            scaleFactor: bounds.width > 0 ? pixelWidth / bounds.width : 1,
            refreshRate: rate > 0 ? rate : nil,
            isMain: CGDisplayIsMain(id) != 0,
            isBuiltIn: CGDisplayIsBuiltin(id) != 0,
            isAsleep: CGDisplayIsAsleep(id) != 0,
            isOnline: CGDisplayIsOnline(id) != 0,
            rotation: CGDisplayRotation(id),
        )
    }

    package static var main: Self { Self(id: CGMainDisplayID()) }

    package static func active() throws(HostFailure) -> [Self] {
        var count: UInt32 = 0
        let sized = unsafe CGGetActiveDisplayList(0, nil, &count)
        guard sized == .success else { throw HostFailure(subject: "CGGetActiveDisplayList", reason: .graphics(HostFailure.GraphicsStatus(sized))) }
        guard count > 0 else { return [] }
        var capacity = Int(count)
        for _ in 0..<4 {
            var ids = [CGDirectDisplayID](repeating: 0, count: capacity)
            var written: UInt32 = 0
            let listed = unsafe CGGetActiveDisplayList(UInt32(capacity), &ids, &written)
            guard listed == .success else { throw HostFailure(subject: "CGGetActiveDisplayList", reason: .graphics(HostFailure.GraphicsStatus(listed))) }
            if Int(written) < capacity { return ids.prefix(Int(written)).map(Self.init(id:)) }
            var current: UInt32 = 0
            let rechecked = unsafe CGGetActiveDisplayList(0, nil, &current)
            guard rechecked == .success else { throw HostFailure(subject: "CGGetActiveDisplayList", reason: .graphics(HostFailure.GraphicsStatus(rechecked))) }
            if current <= written { return ids.prefix(Int(written)).map(Self.init(id:)) }
            capacity = Int(current)
        }
        return []
    }

    package static var isClamshellClosed: Bool {
        let root = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { _ = IOObjectRelease(root) }
        return (unsafe IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
    }

    package static func changes() throws(HostFailure) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let registered: CGError = observers.withLock { held in
            let needsRegistration = held.isEmpty
            held[id] = continuation
            guard needsRegistration else { return .success }
            let status = unsafe CGDisplayRegisterReconfigurationCallback(reconfigurationCallback, nil)
            if status != .success { held[id] = nil }
            return status
        }
        guard registered == .success else {
            throw HostFailure(subject: "CGDisplayRegisterReconfigurationCallback", reason: .graphics(HostFailure.GraphicsStatus(registered)))
        }
        continuation.onTermination = { _ in
            observers.withLock { held in
                held[id] = nil
                if held.isEmpty { _ = unsafe CGDisplayRemoveReconfigurationCallback(reconfigurationCallback, nil) }
            }
        }
        return stream
    }
}
