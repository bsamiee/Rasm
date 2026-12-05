package import CoreGraphics
import Foundation
import IOKit
import Processes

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
        guard sized == .success else { throw HostFailure(subject: "CGGetActiveDisplayList", reason: .mach(ProcessFailure.Status(kernel: sized.rawValue))) }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        let listed = unsafe CGGetActiveDisplayList(count, &ids, &count)
        guard listed == .success else { throw HostFailure(subject: "CGGetActiveDisplayList", reason: .mach(ProcessFailure.Status(kernel: listed.rawValue))) }
        return ids.prefix(Int(count)).map(Self.init(id:))
    }

    package static var isClamshellClosed: Bool {
        let root = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { _ = IOObjectRelease(root) }
        return (unsafe IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
    }

    package static func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        final class Box: Sendable {
            let continuation: AsyncStream<Void>.Continuation
            init(_ continuation: AsyncStream<Void>.Continuation) { self.continuation = continuation }
        }
        let box = Box(continuation)
        let retained = unsafe Unmanaged.passRetained(box).toOpaque()
        let callback: CGDisplayReconfigurationCallBack = { _, _, userInfo in
            guard let userInfo = unsafe userInfo else { return }
            unsafe Unmanaged<Box>.fromOpaque(userInfo).takeUnretainedValue().continuation.yield()
        }
        let registered = unsafe CGDisplayRegisterReconfigurationCallback(callback, retained)
        if registered != .success {
            unsafe Unmanaged<Box>.fromOpaque(retained).release()
            continuation.finish()
            return stream
        }
        let address = UInt(bitPattern: retained)
        continuation.onTermination = { _ in
            guard let pointer = unsafe UnsafeMutableRawPointer(bitPattern: address) else { return }
            _ = unsafe CGDisplayRemoveReconfigurationCallback(callback, pointer)
            unsafe Unmanaged<Box>.fromOpaque(pointer).release()
        }
        return stream
    }
}
