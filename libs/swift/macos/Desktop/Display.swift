public import AppKit
internal import ColorSync
public import CoreGraphics
public import Errors
public import Foundation
internal import Synchronization
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct Display: Equatable, Identifiable, Sendable {
    // --- [TRAVERSAL]

    public enum Traversal: Sendable {
        case forward
        case backward
    }

    public enum Order: Sendable {
        case rows
        case clockwise
    }

    // --- [STAGE_MANAGER]

    public struct StageManager: Equatable, Hashable, Sendable {
        public let isEnabled: Bool
        public let autoHide: Bool
        public let stripEdge: LayoutEdge

        public init(isEnabled: Bool, autoHide: Bool, stripEdge: LayoutEdge = .minX) {
            (self.isEnabled, self.autoHide, self.stripEdge) = (isEnabled, autoHide, stripEdge)
        }

        public var isStripVisible: Bool { isEnabled && !autoHide }

        public static func current() -> Self {
            let windowManager = UserDefaults(suiteName: "com.apple.WindowManager")
            let dock = UserDefaults(suiteName: "com.apple.dock")
            let stripEdge: LayoutEdge =
                switch dock?.string(forKey: "orientation") {
                    case "left": .maxX
                    default: .minX
                }
            return Self(
                isEnabled: windowManager?.bool(forKey: "GloballyEnabled") ?? false,
                autoHide: windowManager?.bool(forKey: "AutoHide") ?? false,
                stripEdge: stripEdge,
            )
        }
    }

    // --- [WORK_AREA]

    public struct WorkArea: Equatable, Sendable {
        public let id: CGDirectDisplayID
        public let uuid: UUID?
        public let bounds: CGRect
        public let usableBounds: CGRect
        public let frame: CGRect
        public let safeAreaInsets: PaddingInsets
        public let auxiliaryTopLeftArea: CGRect?
        public let auxiliaryTopRightArea: CGRect?
        public let notchRect: CGRect?
        public let diagonalInches: Double
        public let bezelRadii: BezelRadii
        public let scale: Double
        public let refreshInterval: Duration?
        public let isMain: Bool
        public let isBuiltIn: Bool
        public let isAsleep: Bool
        public let isOnline: Bool
        public let rotation: Double
        public let toQuartz: CGAffineTransform
        public let toAppKit: CGAffineTransform

        public var hasNotch: Bool { notchRect != nil }

        public var displayFrame: DisplayFrame {
            DisplayFrame(
                id: id,
                bounds: bounds,
                uuid: uuid ?? Display.fallbackUUID(for: id),
                usableBounds: usableBounds,
                diagonalInches: diagonalInches,
                bezelRadii: bezelRadii,
                scale: scale,
                isMain: isMain,
                isBuiltIn: isBuiltIn,
                isAsleep: isAsleep,
                isOnline: isOnline,
                rotation: rotation,
            )
        }

        public func paddedBounds(
            using policy: PaddingPolicy,
            stageManagerStripWidth: Double? = nil,
            stageManagerEdge: LayoutEdge = .minX,
        ) -> CGRect {
            displayFrame.paddedBounds(
                using: policy,
                stageManagerStripWidth: stageManagerStripWidth,
                stageManagerEdge: stageManagerEdge,
            )
        }

        public init(
            id: CGDirectDisplayID,
            bounds: CGRect,
            usableBounds: CGRect,
            frame: CGRect,
            uuid: UUID? = nil,
            safeAreaInsets: PaddingInsets = .zero,
            auxiliaryTopLeftArea: CGRect? = nil,
            auxiliaryTopRightArea: CGRect? = nil,
            notchRect: CGRect? = nil,
            diagonalInches: Double = 0,
            bezelRadii: BezelRadii = .zero,
            scale: Double = 1,
            refreshInterval: Duration? = nil,
            isMain: Bool = false,
            isBuiltIn: Bool = false,
            isAsleep: Bool = false,
            isOnline: Bool = true,
            rotation: Double = 0,
            toQuartz: CGAffineTransform = .identity,
            toAppKit: CGAffineTransform = .identity,
        ) {
            self.id = id
            self.uuid = uuid
            self.bounds = bounds
            self.usableBounds = usableBounds
            self.frame = frame
            self.safeAreaInsets = safeAreaInsets
            self.auxiliaryTopLeftArea = auxiliaryTopLeftArea
            self.auxiliaryTopRightArea = auxiliaryTopRightArea
            self.notchRect = notchRect
            self.diagonalInches = diagonalInches
            self.bezelRadii = bezelRadii
            self.scale = scale
            self.refreshInterval = refreshInterval
            self.isMain = isMain
            self.isBuiltIn = isBuiltIn
            self.isAsleep = isAsleep
            self.isOnline = isOnline
            self.rotation = rotation
            self.toQuartz = toQuartz
            self.toAppKit = toAppKit
        }

        @MainActor
        public init?(screen: NSScreen) {
            guard let id = screen.cgDirectDisplayID else { return nil }
            let bounds = CGDisplayBounds(id)
            let frame = screen.frame
            guard Display.isUsableBounds(frame), Display.isUsableBounds(bounds), frame.size == bounds.size else { return nil }
            let safe = screen.safeAreaInsets
            let unobscured = CGRect(
                x: frame.minX + safe.left,
                y: frame.minY + safe.bottom,
                width: frame.width - safe.left - safe.right,
                height: frame.height - safe.bottom - safe.top,
            )
            guard Display.isUsableBounds(unobscured) else { return nil }
            let visible = screen.visibleFrame.intersection(unobscured)
            guard Display.isUsableBounds(visible) else { return nil }
            let toQuartz = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: bounds.minX - frame.minX, ty: bounds.minY + frame.maxY)
            let usableBounds = visible.applying(toQuartz).intersection(bounds)
            guard Display.isUsableBounds(usableBounds) else { return nil }
            let topLeft = screen.auxiliaryTopLeftArea.flatMap { rect in Display.isUsableBounds(rect) ? rect.applying(toQuartz) : nil }
            let topRight = screen.auxiliaryTopRightArea.flatMap { rect in Display.isUsableBounds(rect) ? rect.applying(toQuartz) : nil }
            let notch: CGRect? =
                switch (safe.top > 0, topLeft, topRight) {
                    case (true, let left?, let right?) where right.minX > left.maxX:
                        CGRect(x: left.maxX, y: bounds.minY, width: right.minX - left.maxX, height: safe.top)
                    default: nil
                }
            let minInterval = screen.minimumRefreshInterval
            self.init(
                id: id,
                bounds: bounds,
                usableBounds: usableBounds,
                frame: frame,
                uuid: Display.uuid(for: id),
                safeAreaInsets: PaddingInsets(top: Double(safe.top), bottom: Double(safe.bottom), left: Double(safe.left), right: Double(safe.right)),
                auxiliaryTopLeftArea: topLeft,
                auxiliaryTopRightArea: topRight,
                notchRect: notch,
                diagonalInches: Display.physicalDiagonalInches(for: id),
                scale: Double(screen.backingScaleFactor),
                refreshInterval: minInterval > 0 ? .seconds(minInterval) : nil,
                isMain: CGDisplayIsMain(id) != 0,
                isBuiltIn: CGDisplayIsBuiltin(id) != 0,
                isAsleep: CGDisplayIsAsleep(id) != 0,
                isOnline: CGDisplayIsOnline(id) != 0,
                rotation: CGDisplayRotation(id),
                toQuartz: toQuartz,
                toAppKit: toQuartz.inverted(),
            )
        }
    }

    // --- [STATE]

    public let id: CGDirectDisplayID
    public let uuid: UUID?
    public let bounds: CGRect
    public let pixelSize: CGSize
    public let scaleFactor: Double
    public let diagonalInches: Double
    public let refreshRate: Double?
    public let isMain: Bool
    public let isBuiltIn: Bool
    public let isAsleep: Bool
    public let isOnline: Bool
    public let rotation: Double

    public var refreshInterval: Duration? {
        refreshRate.flatMap { rate in rate > 0 ? .seconds(1.0 / rate) : nil }
    }

    public var displayFrame: DisplayFrame {
        displayFrame(usableBounds: nil)
    }

    public func displayFrame(usableBounds: CGRect? = nil, bezelRadii: BezelRadii = .zero) -> DisplayFrame {
        DisplayFrame(
            id: id,
            bounds: bounds,
            uuid: uuid ?? Self.fallbackUUID(for: id),
            usableBounds: usableBounds ?? bounds,
            diagonalInches: diagonalInches,
            bezelRadii: bezelRadii,
            scale: scaleFactor,
            isMain: isMain,
            isBuiltIn: isBuiltIn,
            isAsleep: isAsleep,
            isOnline: isOnline,
            rotation: rotation,
        )
    }

    public init(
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
    // --- [IDENTITY]

    public static func uuid(for id: CGDirectDisplayID) -> UUID? {
        guard let identifier = unsafe CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        let bytes = CFUUIDGetUUIDBytes(identifier)
        return withUnsafeBytes(of: bytes) { raw in unsafe UUID(uuid: raw.loadUnaligned(as: uuid_t.self)) }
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

    private static func physicalDiagonalInches(for id: CGDirectDisplayID) -> Double {
        let size = CGDisplayScreenSize(id)
        return size.width > 0 && size.height > 0 ? hypot(size.width, size.height) / 25.4 : 0
    }

    // --- [ENUMERATION]

    public init(id: CGDirectDisplayID) {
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
            uuid: Self.uuid(for: id),
            diagonalInches: Self.physicalDiagonalInches(for: id),
        )
    }

    public static var main: Self { Self(id: CGMainDisplayID()) }

    public static func active() throws(DomainError<DesktopReason>) -> [Self] {
        try unsafe collectDisplays(subject: "CGGetActiveDisplayList") { maxDisplays, buffer, count in
            unsafe CGGetActiveDisplayList(maxDisplays, buffer, count)
        }
    }

    public static func displays(at point: CGPoint) throws(DomainError<DesktopReason>) -> [Self] {
        try unsafe collectDisplays(subject: "CGGetDisplaysWithPoint") { maxDisplays, buffer, count in
            unsafe CGGetDisplaysWithPoint(point, maxDisplays, buffer, count)
        }
    }

    public static func display(at point: CGPoint) throws(DomainError<DesktopReason>) -> Self? {
        try displays(at: point).first
    }

    private static func isUsableBounds(_ rect: CGRect) -> Bool {
        !rect.isInfinite && DisplayFrame.isUsableRect(rect)
    }

    public static func display(at point: CGPoint, in displays: some Collection<Self>) -> Self? {
        displays.first { display in isUsableBounds(display.bounds) && display.bounds.contains(point) }
    }

    @MainActor
    public static func refreshIntervals() -> [CGDirectDisplayID: Duration] {
        Dictionary(
            NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, Duration)? in
                guard let id = screen.cgDirectDisplayID, screen.minimumRefreshInterval > 0 else { return nil }
                return (id, .seconds(screen.minimumRefreshInterval))
            },
            uniquingKeysWith: { first, _ in first },
        )
    }

    private static func collectDisplays(
        subject: String,
        query: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError,
    ) throws(DomainError<DesktopReason>) -> [Self] {
        func readCount() throws(DomainError<DesktopReason>) -> UInt32 {
            var count: UInt32 = 0
            let status = unsafe query(0, nil, &count)
            guard status == .success else { throw DomainError<DesktopReason>(subject: subject, reason: .graphics(GraphicsStatus(status))) }
            return count
        }

        var expected = try readCount()
        for attempt in 1...4 {
            guard expected > 0 else { return [] }
            let capacity = expected == UInt32.max ? expected : expected + 1
            var ids = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(capacity))
            var written: UInt32 = 0
            let status = ids.withUnsafeMutableBufferPointer { buffer in
                unsafe query(capacity, buffer.baseAddress, &written)
            }
            guard status == .success else { throw DomainError<DesktopReason>(subject: subject, reason: .graphics(GraphicsStatus(status))) }
            if written < capacity || written == UInt32.max {
                return ids.prefix(Int(written)).map(Self.init(id:))
            }
            let updated = try readCount()
            if updated <= written {
                return ids.prefix(Int(written)).map(Self.init(id:))
            }
            guard attempt < 4 else {
                throw DomainError<DesktopReason>(subject: subject, reason: .size(expected: Int(updated), read: Int(written)))
            }
            expected = updated
        }
        return []
    }

    // --- [ARRANGEMENT]

    @MainActor
    public static func workAreas() -> [WorkArea] {
        NSScreen.screens.compactMap(WorkArea.init(screen:))
    }

    public func neighbor(
        toward direction: DisplayDirection,
        in displays: some Collection<Self>,
        wraps: Bool = true,
    ) -> Self? {
        let frames = displays.sorted { first, second in first.id < second.id }.map(\.displayFrame)
        return DisplayFrame.directionalTarget(from: id, direction: direction, in: frames, wrap: wraps)
            .flatMap { target in displays.first { display in display.id == target.id } }
    }

    public static func containing(_ coreGraphicsFrame: CGRect, in displays: some Collection<Self>) -> Self? {
        guard isUsableBounds(coreGraphicsFrame) else { return nil }
        let usable = displays.filter { display in isUsableBounds(display.bounds) }
        return usable.first { display in display.bounds.contains(coreGraphicsFrame) }
            ?? DisplayFrame.greatestOverlap(for: coreGraphicsFrame, in: usable.map(\.displayFrame))
            .flatMap { matched in usable.first { display in display.id == matched.id } }
    }

    public static func step(
        _ traversal: Traversal,
        from id: CGDirectDisplayID,
        in displays: some Collection<Self>,
        order: Order = .rows,
        wraps: Bool = true,
    ) -> Self? {
        let positioned = displays.filter { display in isUsableBounds(display.bounds) }
        let ordered: [Self] =
            switch order {
                case .rows: zOrdered(positioned)
                case .clockwise where positioned.count <= 2: zOrdered(positioned)
                case .clockwise: DisplayFrame.clockwise(positioned, id: \.id, bounds: \.bounds)
            }
        guard let current = ordered.firstIndex(where: { display in display.id == id }) else { return nil }
        return switch traversal {
            case .forward: ordered.dropFirst(current + 1).first ?? (wraps ? ordered.first : nil)
            case .backward: ordered.prefix(current).last ?? (wraps ? ordered.last : nil)
        }
    }

    private static func zOrdered(_ displays: [Self]) -> [Self] {
        let byID = Dictionary(displays.map { display in (display.id, display) }) { first, _ in first }
        return DisplayFrame.zOrdered(displays.map(\.displayFrame)).compactMap { frame in byID[frame.id] }
    }

    // --- [RECONFIGURATION]

    private struct ReconfigurationState: ~Copyable {
        var isRegistered = false
        var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    }

    private static let reconfiguration = Mutex(ReconfigurationState())

    private static let reconfigurationCallback: CGDisplayReconfigurationCallBack = { _, flags, _ in
        guard !flags.contains(.beginConfigurationFlag) else { return }
        let continuations = reconfiguration.withLock { state in Array(state.observers.values) }
        for continuation in continuations { continuation.yield() }
    }

    public static func changes() throws(DomainError<DesktopReason>) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let status: CGError = reconfiguration.withLock { state in
            state.observers[id] = continuation
            guard !state.isRegistered else { return .success }
            let registered = unsafe CGDisplayRegisterReconfigurationCallback(reconfigurationCallback, nil)
            switch registered {
                case .success: state.isRegistered = true
                default: _ = state.observers.removeValue(forKey: id)
            }
            return registered
        }
        guard status == .success else {
            throw DomainError<DesktopReason>(subject: "CGDisplayRegisterReconfigurationCallback", reason: .graphics(GraphicsStatus(status)))
        }
        continuation.onTermination = { _ in
            reconfiguration.withLock { state in
                _ = state.observers.removeValue(forKey: id)
                guard state.isRegistered, state.observers.isEmpty else { return }
                if unsafe CGDisplayRemoveReconfigurationCallback(reconfigurationCallback, nil) == .success {
                    state.isRegistered = false
                }
            }
        }
        return stream
    }
}

extension EdgeSnapState.DisplayTarget where DisplayID == CGDirectDisplayID {
    public init(_ workArea: Display.WorkArea) {
        self.init(displayID: workArea.id, bounds: workArea.bounds, usableBounds: workArea.usableBounds)
    }
}

extension EdgeSnapState where DisplayID == CGDirectDisplayID {
    public static func resolve(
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
