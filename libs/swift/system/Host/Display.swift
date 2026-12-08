package import AppKit
package import CoreGraphics
import Dispatch
import Foundation
import IOKit
import IOKit.pwr_mgt
import Synchronization
import os

// --- [MODELS] --------------------------------------------------------------------------

package struct Display: Equatable, Identifiable, Sendable {
    // --- [TRAVERSAL]

    package enum Traversal: Sendable {
        case forward, backward
    }

    package enum Order: Sendable {
        case rows, clockwise
    }

    // --- [WORK_AREA]

    package struct WorkArea: Sendable {
        package let id: CGDirectDisplayID
        package let bounds: CGRect
        package let usableBounds: CGRect
        package let frame: CGRect
        package let toQuartz: CGAffineTransform
        package let toAppKit: CGAffineTransform

        @MainActor
        package init?(screen: NSScreen) {
            guard let id = screen.cgDirectDisplayID else { return nil }
            let bounds = CGDisplayBounds(id)
            let frame = screen.frame
            guard DesktopGeometry.isUsable(frame), DesktopGeometry.isUsable(bounds), frame.size == bounds.size else { return nil }
            let safe = screen.safeAreaInsets
            let unobscured = CGRect(
                x: frame.minX + safe.left,
                y: frame.minY + safe.bottom,
                width: frame.width - safe.left - safe.right,
                height: frame.height - safe.bottom - safe.top,
            )
            guard unobscured.size.width > 0, unobscured.size.height > 0 else { return nil }
            let visible = screen.visibleFrame.intersection(unobscured)
            guard DesktopGeometry.isUsable(visible) else { return nil }
            let toQuartz = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: bounds.minX - frame.minX, ty: bounds.minY + frame.maxY)
            let usableBounds = visible.applying(toQuartz).intersection(bounds)
            guard DesktopGeometry.isUsable(usableBounds) else { return nil }
            self.id = id
            self.bounds = bounds
            self.usableBounds = usableBounds
            self.frame = frame
            self.toQuartz = toQuartz
            self.toAppKit = toQuartz.inverted()
        }
    }

    // --- [STATE]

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
    // --- [ENUMERATION]

    init(id: CGDirectDisplayID) {
        let bounds = CGDisplayBounds(id)
        let mode = CGDisplayCopyDisplayMode(id)
        let pixelWidth = mode.map { mode in Double(mode.pixelWidth) } ?? Double(CGDisplayPixelsWide(id))
        let pixelHeight = mode.map { mode in Double(mode.pixelHeight) } ?? Double(CGDisplayPixelsHigh(id))
        let pointWidth = mode.map { mode in Double(mode.width) } ?? Double(bounds.width)
        let rate = mode?.refreshRate ?? 0
        self.init(
            id: id,
            bounds: bounds,
            pixelSize: CGSize(width: pixelWidth, height: pixelHeight),
            scaleFactor: pointWidth > 0 ? pixelWidth / pointWidth : 1,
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
        func count() throws(HostFailure) -> UInt32 {
            var count: UInt32 = 0
            let status = unsafe CGGetActiveDisplayList(0, nil, &count)
            guard status == .success else { throw HostFailure(subject: "CGGetActiveDisplayList", reason: .graphics(status)) }
            return count
        }

        var expected = try count()
        guard expected > 0 else { return [] }
        var written: UInt32 = 0
        for _ in 0..<4 {
            let capacity = expected == UInt32.max ? expected : expected + 1
            var ids = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(capacity))
            let status = unsafe CGGetActiveDisplayList(capacity, &ids, &written)
            guard status == .success else { throw HostFailure(subject: "CGGetActiveDisplayList", reason: .graphics(status)) }
            if written < capacity || written == UInt32.max { return ids.prefix(Int(written)).map(Self.init(id:)) }
            expected = try count()
            if expected <= written { return ids.prefix(Int(written)).map(Self.init(id:)) }
        }
        throw HostFailure(subject: "CGGetActiveDisplayList", reason: .size(expected: Int(expected), read: Int(written)))
    }

    // --- [ARRANGEMENT]

    @MainActor
    package static func workAreas() -> [WorkArea] {
        NSScreen.screens.compactMap { screen in WorkArea(screen: screen) }
    }

    package func neighbor(
        toward direction: DesktopGeometry.Direction,
        in displays: some Collection<Self>,
        wraps: Bool = true,
    ) -> Self? {
        DesktopGeometry.directionalTarget(
            from: .frame(coreGraphics: bounds, excluding: id, minimumSharedSpan: .absolute(1), wraps: wraps),
            toward: direction,
            in: displays.sorted { first, second in first.id < second.id },
            id: \.id,
            coreGraphicsFrame: \.bounds,
        )
    }

    package static func containing(_ coreGraphicsFrame: CGRect, in displays: some Collection<Self>) -> Self? {
        guard DesktopGeometry.isUsable(coreGraphicsFrame) else { return nil }
        return displays.first { display in DesktopGeometry.isUsable(display.bounds) && display.bounds.contains(coreGraphicsFrame) }
            ?? DesktopGeometry.greatestOverlap(with: coreGraphicsFrame, in: displays, bounds: \.bounds)
    }

    package static func step(
        _ traversal: Traversal,
        from id: CGDirectDisplayID,
        in displays: some Collection<Self>,
        order: Order = .rows,
        wraps: Bool = true,
    ) -> Self? {
        let positioned = displays.filter { display in DesktopGeometry.isUsable(display.bounds) }
        let ordered =
            switch order {
                case .rows: rows(in: positioned)
                case .clockwise where positioned.count <= 2: rows(in: positioned)
                case .clockwise: DesktopGeometry.clockwise(positioned)
            }
        guard let current = ordered.firstIndex(where: { display in display.id == id }) else { return nil }
        return switch traversal {
            case .forward: ordered.dropFirst(current + 1).first ?? (wraps ? ordered.first : nil)
            case .backward: ordered.prefix(current).last ?? (wraps ? ordered.last : nil)
        }
    }

    private static func rows(in displays: [Self]) -> [Self] {
        let fromTop = displays.sorted { first, second in
            (first.bounds.minY, first.bounds.minX, first.id) < (second.bounds.minY, second.bounds.minX, second.id)
        }
        let groups = sequence(state: fromTop[...]) { pending -> [Self]? in
            guard let leader = pending.first else { return nil }
            var bottom = leader.bounds.maxY
            let row = pending.prefix { display in
                guard display.bounds.minY < bottom else { return false }
                bottom = min(bottom, display.bounds.maxY)
                return true
            }
            pending = pending.dropFirst(row.count)
            return row.sorted { first, second in
                (first.bounds.minX, first.bounds.minY, first.id) < (second.bounds.minX, second.bounds.minY, second.id)
            }
        }
        return Array(groups.joined())
    }

    // --- [CLAMSHELL]

    package static var isClamshellClosed: Bool {
        let root = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { _ = IOObjectRelease(root) }
        return (unsafe IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
    }

    // --- [RECONFIGURATION]

    private static let registration = Mutex<Bool>(false)
    private static let observers = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])
    private static let reconfigurationQueue = DispatchQueue(label: String(reflecting: Self.self))

    private static let reconfigurationCallback: CGDisplayReconfigurationCallBack = { _, flags, _ in
        guard !flags.contains(.beginConfigurationFlag) else { return }
        let continuations = observers.withLock { held in Array(held.values) }
        guard !continuations.isEmpty else { return }
        reconfigurationQueue.async {
            for continuation in continuations { continuation.yield() }
        }
    }

    package static func changes() throws(HostFailure) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let registered: CGError = registration.withLock { isRegistered in
            observers.withLock { held in held[id] = continuation }
            guard !isRegistered else { return .success }
            let status = unsafe CGDisplayRegisterReconfigurationCallback(reconfigurationCallback, nil)
            if status == .success {
                isRegistered = true
            } else {
                observers.withLock { held in held[id] = nil }
            }
            return status
        }
        guard registered == .success else {
            throw HostFailure(subject: "CGDisplayRegisterReconfigurationCallback", reason: .graphics(registered))
        }
        continuation.onTermination = { _ in
            let wasLast = observers.withLock { held in held.removeValue(forKey: id) != nil && held.isEmpty }
            guard wasLast else { return }
            reconfigurationQueue.async {
                let status = registration.withLock { isRegistered -> CGError in
                    guard isRegistered, (observers.withLock { held in held.isEmpty }) else { return .success }
                    let status = unsafe CGDisplayRemoveReconfigurationCallback(reconfigurationCallback, nil)
                    if status == .success { isRegistered = false }
                    return status
                }
                if status != .success {
                    Logger().error("CGDisplayRemoveReconfigurationCallback failed with status \(status.rawValue)")
                }
            }
        }
        return stream
    }
}
