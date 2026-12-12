public import AppKit
internal import ColorSync
internal import Concurrency
public import CoreGraphics
public import Errors
internal import Foundation
public import Tagged
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

@dynamicMemberLookup public struct Display: Equatable, Identifiable, Sendable {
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

    public enum StageManager: Hashable, Sendable {
        case off
        case shown(LayoutEdge)
        case hidden(LayoutEdge)

        public static func current() -> Self {
            let manager = UserDefaults(suiteName: "com.apple.WindowManager")
            let edge: LayoutEdge = UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") == "left" ? .maxX : .minX
            return switch (manager?.bool(forKey: "GloballyEnabled") ?? false, manager?.bool(forKey: "AutoHide") ?? false) {
            case (false, _): .off
            case (true, false): .shown(edge)
            case (true, true): .hidden(edge)
            }
        }
    }

    // --- [WORK_AREA]

    @dynamicMemberLookup public struct WorkArea: Equatable, Sendable {
        public let displayFrame: DisplayFrame
        public let frame: CGRect
        public internal(set) var safeAreaInsets: PaddingInsets = .zero
        public internal(set) var auxiliaryTopLeftArea: CGRect?
        public internal(set) var auxiliaryTopRightArea: CGRect?
        public internal(set) var refreshInterval: Duration?

        public var id: CGDirectDisplayID { displayFrame.id.rawValue }

        public var toQuartz: CGAffineTransform { Self.flip(displayFrame.bounds, frame) }

        public var toAppKit: CGAffineTransform { toQuartz.inverted() }

        public var notchRect: CGRect? {
            switch (auxiliaryTopLeftArea, auxiliaryTopRightArea) {
            case let (left?, right?) where safeAreaInsets.top > 0 && right.minX > left.maxX:
                CGRect(x: left.maxX, y: displayFrame.bounds.minY, width: right.minX - left.maxX, height: safeAreaInsets.top)
            case (_, _): nil
            }
        }

        public subscript<Value>(dynamicMember path: KeyPath<DisplayFrame, Value>) -> Value { displayFrame[keyPath: path] }

        fileprivate static func flip(_ bounds: CGRect, _ frame: CGRect) -> CGAffineTransform { CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: bounds.minX - frame.minX, ty: bounds.minY + frame.maxY) }
    }

    // --- [STATE]

    public let displayFrame: DisplayFrame
    public let pixelSize: CGSize
    public let refreshInterval: Duration?

    public var id: CGDirectDisplayID { displayFrame.id.rawValue }

    public subscript<Value>(dynamicMember path: KeyPath<DisplayFrame, Value>) -> Value { displayFrame[keyPath: path] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {
    // --- [ENUMERATION]

    public init(id: CGDirectDisplayID) {
        let bounds = CGDisplayBounds(id)
        let mode = CGDisplayCopyDisplayMode(id)
        let pixels = mode.map { mode in CGSize(width: mode.pixelWidth, height: mode.pixelHeight) } ?? CGSize(width: CGDisplayPixelsWide(id), height: CGDisplayPixelsHigh(id))
        let points = mode.map { mode in CGFloat(mode.width) } ?? bounds.width
        self.init(
            displayFrame: DisplayFrame(display: id, bounds: bounds, scale: points > 0 ? pixels.width / points : 1), pixelSize: pixels,
            refreshInterval: mode.flatMap { mode in mode.refreshRate > 0 ? .seconds(1 / mode.refreshRate) : nil })
    }

    public static func active() throws(DomainError<DesktopReason>) -> [Self] { try unsafe listed("CGGetActiveDisplayList", CGGetActiveDisplayList).map(Self.init(id:)) }

    public static func ids(at point: CGPoint) throws(DomainError<DesktopReason>) -> [CGDirectDisplayID] {
        try unsafe listed("CGGetDisplaysWithPoint") { capacity, ids, count in unsafe CGGetDisplaysWithPoint(point, capacity, ids, count) }
    }

    @MainActor public static func refreshIntervals() -> [CGDirectDisplayID: Duration] {
        Dictionary(
            NSScreen.screens.compactMap { screen in screen.cgDirectDisplayID.flatMap { id in screen.refreshInterval.map { interval in (id, interval) } } }, uniquingKeysWith: { first, _ in first })
    }

    private static func listed(
        _ subject: String, attempts: Int = 4, _ query: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) throws(DomainError<DesktopReason>) -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        let capacity = try unsafe query(0, nil, &count).checked(subject) { count + 1 }
        let ids = try unsafe [CGDirectDisplayID](unsafeUninitializedCapacity: Int(capacity)) { buffer, written throws(DomainError<DesktopReason>) in
            var listed: UInt32 = 0
            written = try Int(unsafe query(capacity, buffer.baseAddress, &listed).checked(subject) { listed })
        }
        return switch (ids.count, attempts) {
        case (..<Int(capacity), _): ids
        case (_, ...1): throw .init(subject: subject, reason: .size(expected: Int(count), read: ids.count))
        case (_, _): try unsafe listed(subject, attempts: attempts - 1, query)
        }
    }

    // --- [ARRANGEMENT]

    @MainActor public static func workAreas() -> [WorkArea] { NSScreen.screens.compactMap(\.workArea) }

    public func neighbor(toward direction: DisplayDirection, in displays: some Collection<Self>, wraps: Bool = true) -> Self? {
        Self.matching(
            DisplayFrame.directionalTarget(from: displayFrame.id, direction: direction, in: displays.sorted { first, second in first.id < second.id }.map(\.displayFrame), wrap: wraps), in: displays)
    }

    public static func containing(_ frame: CGRect, in displays: some Collection<Self>) -> Self? {
        let usable = frame.isFiniteNonEmpty ? displays.filter(\.bounds.isFiniteNonEmpty) : []
        return usable.first { display in display.bounds.contains(frame) } ?? matching(DisplayFrame.greatestOverlap(for: frame, in: usable.map(\.displayFrame)), in: usable)
    }

    public static func step(_ traversal: Traversal, from id: CGDirectDisplayID, in displays: some Collection<Self>, order: Order = .rows, wraps: Bool = true) -> Self? {
        let positioned = displays.filter(\.bounds.isFiniteNonEmpty)
        let ordered: [Self] =
            switch (order, positioned.count) {
            case (.clockwise, 3...): DisplayFrame.clockwise(positioned, id: \.id, bounds: \.bounds)
            case (.rows, _), (.clockwise, _): DisplayFrame.zOrdered(positioned.map(\.displayFrame)).compactMap { frame in matching(frame, in: positioned) }
            }
        let ring: [Self] =
            switch traversal {
            case .forward: ordered
            case .backward: ordered.reversed()
            }
        return ring.firstIndex { display in display.id == id }.flatMap { current in ring.dropFirst(current + 1).first ?? (wraps ? ring.first : nil) }
    }

    private static func matching(_ frame: DisplayFrame?, in displays: some Collection<Self>) -> Self? { frame.flatMap { frame in displays.first { display in display.displayFrame == frame } } }

    // --- [RECONFIGURATION]

    private static let reconfiguration = Broadcast<CGDisplayChangeSummaryFlags>()

    private static let reconfigured: CGDisplayReconfigurationCallBack = { _, flags, _ in reconfiguration.yield(flags) }

    public static func changes() throws(DomainError<DesktopReason>) -> some AsyncSequence<Void, Never> & Sendable {
        try reconfiguration.stream(bufferingPolicy: .bufferingNewest(1)) { () throws(DomainError<DesktopReason>) in
            try unsafe CGDisplayRegisterReconfigurationCallback(reconfigured, nil).checked("CGDisplayRegisterReconfigurationCallback") {
                { @Sendable in _ = unsafe CGDisplayRemoveReconfigurationCallback(reconfigured, nil) }
            }
        }.filter { flags in !flags.contains(.beginConfigurationFlag) }.map { _ in () }
    }
}

extension DisplayFrame {
    fileprivate init(display id: CGDirectDisplayID, bounds: CGRect, scale: Double, usableBounds: CGRect? = nil) {
        let millimeters = CGDisplayScreenSize(id)
        let identifier = unsafe CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        self.init(
            id: ID(rawValue: id), bounds: bounds,
            uuid: UUID(
                uuid: unsafe identifier.map { identifier in unsafe unsafeBitCast(CFUUIDGetUUIDBytes(identifier), to: uuid_t.self) }
                    ?? unsafeBitCast((UInt64.zero, UInt64(id).bigEndian), to: uuid_t.self)), usableBounds: usableBounds,
            diagonalInches: millimeters.isPositiveFinite ? hypot(millimeters.width, millimeters.height) / 25.4 : 0, scale: scale, isMain: CGDisplayIsMain(id) != 0,
            isBuiltIn: CGDisplayIsBuiltin(id) != 0, isAsleep: CGDisplayIsAsleep(id) != 0, isOnline: CGDisplayIsOnline(id) != 0, rotation: CGDisplayRotation(id))
    }
}

extension NSScreen {
    public var workArea: Display.WorkArea? {
        let safe = safeAreaInsets
        let unobscured = CGRect(x: frame.minX + safe.left, y: frame.minY + safe.bottom, width: max(0, frame.width - safe.left - safe.right), height: max(0, frame.height - safe.bottom - safe.top))
        let measured = cgDirectDisplayID.map { id in
            let bounds = CGDisplayBounds(id)
            let toQuartz = Display.WorkArea.flip(bounds, frame)
            return (id: id, bounds: bounds, toQuartz: toQuartz, usable: visibleFrame.intersection(unobscured).applying(toQuartz).intersection(bounds))
        }
        return switch measured {
        case let display? where display.bounds.isFiniteNonEmpty && display.bounds.size == frame.size && display.usable.isFiniteNonEmpty:
            Display.WorkArea(
                displayFrame: DisplayFrame(display: display.id, bounds: display.bounds, scale: backingScaleFactor, usableBounds: display.usable), frame: frame,
                safeAreaInsets: PaddingInsets(top: safe.top, bottom: safe.bottom, left: safe.left, right: safe.right), auxiliaryTopLeftArea: auxiliaryTopLeftArea?.applying(display.toQuartz),
                auxiliaryTopRightArea: auxiliaryTopRightArea?.applying(display.toQuartz), refreshInterval: refreshInterval)
        case _: nil
        }
    }

    fileprivate var refreshInterval: Duration? { minimumRefreshInterval > 0 ? .seconds(minimumRefreshInterval) : nil }
}

extension CGError {
    fileprivate func checked<Value>(_ subject: String, _ value: () -> Value) throws(DomainError<DesktopReason>) -> Value {
        switch self {
        case .success: value()
        case let failure: throw .init(subject: subject, reason: .graphics(GraphicsStatus(failure)))
        }
    }
}

extension EdgeSnapState.DisplayTarget where DisplayID == DisplayFrame.ID {
    public init(_ workArea: Display.WorkArea) { self.init(displayID: workArea.displayFrame.id, bounds: workArea.bounds, usableBounds: workArea.usableBounds) }
}
