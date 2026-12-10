package import AppKit
import ColorSync
package import CoreGraphics
import Dispatch
package import Foundation
import IOKit
import IOKit.pwr_mgt
import Synchronization
package import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

package struct Display: Equatable, Identifiable, Sendable {
    // --- [TRAVERSAL]

    package enum Traversal: Sendable {
        case forward
        case backward
    }

    package enum Order: Sendable {
        case rows
        case clockwise
    }

    // --- [WORK_AREA]

    package struct WorkArea: Equatable, Sendable {
        package let id: CGDirectDisplayID
        package let uuid: UUID?
        package let bounds: CGRect
        package let usableBounds: CGRect
        package let frame: CGRect
        package let diagonalInches: Double
        package let scale: Double
        package let toQuartz: CGAffineTransform
        package let toAppKit: CGAffineTransform

        package var displayFrame: DisplayFrame {
            DisplayFrame(
                id: id,
                bounds: bounds,
                uuid: uuid ?? Display.fallbackUUID(for: id),
                usableBounds: usableBounds,
                diagonalInches: diagonalInches,
                scale: scale,
            )
        }

        package init(
            id: CGDirectDisplayID,
            bounds: CGRect,
            usableBounds: CGRect,
            frame: CGRect,
            uuid: UUID? = nil,
            diagonalInches: Double = 0,
            scale: Double = 1,
            toQuartz: CGAffineTransform = .identity,
            toAppKit: CGAffineTransform = .identity,
        ) {
            self.id = id
            self.uuid = uuid
            self.bounds = bounds
            self.usableBounds = usableBounds
            self.frame = frame
            self.diagonalInches = diagonalInches
            self.scale = scale
            self.toQuartz = toQuartz
            self.toAppKit = toAppKit
        }

        @MainActor
        package init?(screen: NSScreen) {
            guard let id = screen.cgDirectDisplayID else { return nil }
            let bounds = CGDisplayBounds(id)
            let frame = screen.frame
            guard Display.isUsable(frame), Display.isUsable(bounds), frame.size == bounds.size else { return nil }
            let safe = screen.safeAreaInsets
            let unobscured = CGRect(
                x: frame.minX + safe.left,
                y: frame.minY + safe.bottom,
                width: frame.width - safe.left - safe.right,
                height: frame.height - safe.bottom - safe.top,
            )
            guard unobscured.size.width > 0, unobscured.size.height > 0 else { return nil }
            let visible = screen.visibleFrame.intersection(unobscured)
            guard Display.isUsable(visible) else { return nil }
            let toQuartz = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: bounds.minX - frame.minX, ty: bounds.minY + frame.maxY)
            let usableBounds = visible.applying(toQuartz).intersection(bounds)
            guard Display.isUsable(usableBounds) else { return nil }
            self.init(
                id: id,
                bounds: bounds,
                usableBounds: usableBounds,
                frame: frame,
                uuid: Display.displayUUID(for: id),
                diagonalInches: Display.physicalDiagonalInches(for: id),
                scale: Double(screen.backingScaleFactor),
                toQuartz: toQuartz,
                toAppKit: toQuartz.inverted(),
            )
        }
    }

    // --- [STATE]

    package let id: CGDirectDisplayID
    package let uuid: UUID?
    package let bounds: CGRect
    package let pixelSize: CGSize
    package let scaleFactor: Double
    package let diagonalInches: Double
    package let refreshRate: Double?
    package let isMain: Bool
    package let isBuiltIn: Bool
    package let isAsleep: Bool
    package let isOnline: Bool
    package let rotation: Double

    package var displayFrame: DisplayFrame {
        DisplayFrame(
            id: id,
            bounds: bounds,
            uuid: uuid ?? Self.fallbackUUID(for: id),
            usableBounds: bounds,
            diagonalInches: diagonalInches,
            scale: scaleFactor,
            isMain: isMain,
            isBuiltIn: isBuiltIn,
            isAsleep: isAsleep,
            isOnline: isOnline,
            rotation: rotation,
        )
    }

    package init(
        id: CGDirectDisplayID,
        bounds: CGRect,
        pixelSize: CGSize,
        scaleFactor: Double,
        refreshRate: Double?,
        isMain: Bool,
        isBuiltIn: Bool,
        isAsleep: Bool,
        isOnline: Bool,
        rotation: Double,
        uuid: UUID? = nil,
        diagonalInches: Double = 0,
    ) {
        self.id = id
        self.uuid = uuid
        self.bounds = bounds
        self.pixelSize = pixelSize
        self.scaleFactor = scaleFactor
        self.diagonalInches = diagonalInches
        self.refreshRate = refreshRate
        self.isMain = isMain
        self.isBuiltIn = isBuiltIn
        self.isAsleep = isAsleep
        self.isOnline = isOnline
        self.rotation = rotation
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {
    // --- [GEOMETRY]

    static func isUsable(_ frame: CGRect) -> Bool {
        !frame.isInfinite && frame.minX < frame.maxX && frame.minY < frame.maxY
            && frame.minX.isFinite && frame.maxX.isFinite && frame.minY.isFinite && frame.maxY.isFinite
            && frame.width.isFinite && frame.height.isFinite
    }

    private static func fallbackUUID(for id: CGDirectDisplayID) -> UUID {
        UUID(
            uuid: (
                0, 0, 0, 0,
                0, 0, 0, 0,
                0, 0, 0, 0,
                UInt8(truncatingIfNeeded: id >> 24),
                UInt8(truncatingIfNeeded: id >> 16),
                UInt8(truncatingIfNeeded: id >> 8),
                UInt8(truncatingIfNeeded: id),
            )
        )
    }

    private static func displayUUID(for id: CGDirectDisplayID) -> UUID? {
        guard let identifier = unsafe CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        let bytes = CFUUIDGetUUIDBytes(identifier)
        return UUID(
            uuid: (
                bytes.byte0, bytes.byte1, bytes.byte2, bytes.byte3,
                bytes.byte4, bytes.byte5, bytes.byte6, bytes.byte7,
                bytes.byte8, bytes.byte9, bytes.byte10, bytes.byte11,
                bytes.byte12, bytes.byte13, bytes.byte14, bytes.byte15,
            )
        )
    }

    private static func physicalDiagonalInches(for id: CGDirectDisplayID) -> Double {
        let size = CGDisplayScreenSize(id)
        guard size.width > 0, size.height > 0 else { return 0 }
        return hypot(size.width, size.height) / 25.4
    }

    // --- [ENUMERATION]

    package init(id: CGDirectDisplayID) {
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
            uuid: Self.displayUUID(for: id),
            diagonalInches: Self.physicalDiagonalInches(for: id),
        )
    }

    package static var main: Self { Self(id: CGMainDisplayID()) }

    package static func active() throws(DesktopError) -> [Self] {
        func count() throws(DesktopError) -> UInt32 {
            var count: UInt32 = 0
            let status = unsafe CGGetActiveDisplayList(0, nil, &count)
            guard status == .success else { throw DesktopError(subject: "CGGetActiveDisplayList", reason: .graphics(GraphicsStatus(status))) }
            return count
        }

        func readActive(expected: UInt32, remainingAttempts: Int) throws(DesktopError) -> [Self] {
            guard expected > 0 else { return [] }
            let capacity = expected == UInt32.max ? expected : expected + 1
            var ids = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(capacity))
            var written: UInt32 = 0
            let status = unsafe CGGetActiveDisplayList(capacity, &ids, &written)
            guard status == .success else { throw DesktopError(subject: "CGGetActiveDisplayList", reason: .graphics(GraphicsStatus(status))) }
            if written < capacity || written == UInt32.max {
                return ids.prefix(Int(written)).map(Self.init(id:))
            }
            let updated = try count()
            if updated <= written {
                return ids.prefix(Int(written)).map(Self.init(id:))
            }
            guard remainingAttempts > 1 else {
                throw DesktopError(subject: "CGGetActiveDisplayList", reason: .size(expected: Int(updated), read: Int(written)))
            }
            return try readActive(expected: updated, remainingAttempts: remainingAttempts - 1)
        }

        return try readActive(expected: try count(), remainingAttempts: 4)
    }

    // --- [ARRANGEMENT]

    @MainActor
    package static func workAreas() -> [WorkArea] {
        NSScreen.screens.compactMap(WorkArea.init(screen:))
    }

    package func neighbor(
        toward direction: DisplayDirection,
        in displays: some Collection<Self>,
        wraps: Bool = true,
    ) -> Self? {
        let frames = displays.sorted { first, second in first.id < second.id }.map(\.displayFrame)
        guard let target = DisplayFrame.directionalTarget(from: id, direction: direction, in: frames, wrap: wraps) else { return nil }
        return displays.first { display in display.id == target.id }
    }

    package static func containing(_ coreGraphicsFrame: CGRect, in displays: some Collection<Self>) -> Self? {
        guard isUsable(coreGraphicsFrame) else { return nil }
        if let containing = displays.first(where: { display in isUsable(display.bounds) && display.bounds.contains(coreGraphicsFrame) }) {
            return containing
        }
        let frames = displays.filter { display in isUsable(display.bounds) }.map(\.displayFrame)
        guard let matched = DisplayFrame.greatestOverlap(for: coreGraphicsFrame, in: frames) else { return nil }
        return displays.first { display in display.id == matched.id }
    }

    package static func step(
        _ traversal: Traversal,
        from id: CGDirectDisplayID,
        in displays: some Collection<Self>,
        order: Order = .rows,
        wraps: Bool = true,
    ) -> Self? {
        let positioned = displays.filter { display in isUsable(display.bounds) }
        let ordered: [Self] =
            switch order {
                case .rows: rows(in: positioned)
                case .clockwise where positioned.count <= 2: rows(in: positioned)
                case .clockwise: DisplayFrame.clockwise(positioned, id: \.id, bounds: \.bounds)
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
}

extension EdgeSnapState.DisplayTarget where DisplayID == CGDirectDisplayID {
    package init(_ workArea: Display.WorkArea) {
        self.init(displayID: workArea.id, bounds: workArea.bounds, usableBounds: workArea.usableBounds)
    }
}

extension EdgeSnapState where DisplayID == CGDirectDisplayID {
    package static func resolve(
        cursor: CGPoint,
        on workArea: Display.WorkArea,
        velocity: CGVector = .zero,
        otherDisplays: [Display.WorkArea] = [],
        compoundAreas: [CompoundSnapArea]? = nil,
        previous: Self? = nil,
        policy: EdgeSnapPolicy = .standard,
    ) -> Self? {
        resolve(
            cursor: cursor,
            on: DisplayTarget(workArea),
            velocity: velocity,
            otherDisplays: otherDisplays.map(DisplayTarget.init),
            compoundAreas: compoundAreas,
            previous: previous,
            policy: policy,
        )
    }
}

extension Display {
    // --- [CLAMSHELL]

    package static var isClamshellClosed: Bool {
        let root = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { _ = IOObjectRelease(root) }
        return (unsafe IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
    }

    // --- [RECONFIGURATION]

    private struct ReconfigurationState {
        var isRegistered = false
        var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    }

    private static let reconfigurationState = Mutex(ReconfigurationState())
    private static let reconfigurationQueue = DispatchQueue(label: String(reflecting: Self.self))

    private static let reconfigurationCallback: CGDisplayReconfigurationCallBack = { _, flags, _ in
        guard !flags.contains(.beginConfigurationFlag) else { return }
        let continuations = reconfigurationState.withLock { state in Array(state.observers.values) }
        guard !continuations.isEmpty else { return }
        reconfigurationQueue.async {
            for continuation in continuations { continuation.yield() }
        }
    }

    package static func changes() throws(DesktopError) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let registered: CGError = reconfigurationState.withLock { state in
            if !state.isRegistered {
                let status = unsafe CGDisplayRegisterReconfigurationCallback(reconfigurationCallback, nil)
                guard status == .success else { return status }
                state.isRegistered = true
            }
            state.observers[id] = continuation
            return .success
        }
        guard registered == .success else {
            throw DesktopError(subject: "CGDisplayRegisterReconfigurationCallback", reason: .graphics(GraphicsStatus(registered)))
        }
        continuation.onTermination = { _ in
            let shouldRemove = reconfigurationState.withLock { state in
                state.observers.removeValue(forKey: id) != nil && state.isRegistered && state.observers.isEmpty
            }
            guard shouldRemove else { return }
            reconfigurationQueue.async {
                reconfigurationState.withLock { state in
                    guard state.isRegistered, state.observers.isEmpty else { return }
                    let status = unsafe CGDisplayRemoveReconfigurationCallback(reconfigurationCallback, nil)
                    if status == .success { state.isRegistered = false }
                }
            }
        }
        return stream
    }
}
