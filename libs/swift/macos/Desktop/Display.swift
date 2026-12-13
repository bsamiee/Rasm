package import AppKit
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import Tagged

// --- [MODELS] --------------------------------------------------------------------------

public struct MenuBarClearance: Hashable, Sendable {
    // --- [PROPERTIES]

    public let displayID: CGDirectDisplayID
    public let menuBarHeight: Double
    public let leftOccupiedMaxX: Double
    public let rightOccupiedMinX: Double
    public let notch: Range<Double>?

    // --- [PROJECTIONS]

    public var clearSpans: [Range<Double>] { Array(RangeSet(leftOccupiedMaxX..<rightOccupiedMinX).subtracting(notch.map(RangeSet.init) ?? RangeSet()).ranges) }

    public var clearSpan: Range<Double>? { clearSpans.max { first, second in first.upperBound - first.lowerBound < second.upperBound - second.lowerBound } }

    public var unobstructedWidth: Double { clearSpan.map { span in span.upperBound - span.lowerBound } ?? 0 }

    // --- [INITIALIZATION]

    public init(displayID: CGDirectDisplayID, menuBarHeight: Double, leftOccupiedMaxX: Double, rightOccupiedMinX: Double, notch: Range<Double>? = nil) {
        self.displayID = displayID
        self.menuBarHeight = max(0, menuBarHeight)
        self.leftOccupiedMaxX = leftOccupiedMaxX
        self.rightOccupiedMinX = max(leftOccupiedMaxX, rightOccupiedMinX)
        self.notch = notch
    }
}

@dynamicMemberLookup public struct Display: Equatable, Identifiable, Sendable {
    // --- [STATE]

    public let displayFrame: DisplayFrame
    public let pixelSize: CGSize
    public let refreshInterval: Duration?

    package init(displayFrame: DisplayFrame, pixelSize: CGSize? = nil, refreshInterval: Duration? = nil) {
        self.displayFrame = displayFrame
        self.pixelSize = pixelSize ?? CGSize(width: displayFrame.bounds.width * displayFrame.scale, height: displayFrame.bounds.height * displayFrame.scale)
        self.refreshInterval = refreshInterval
    }

    public var id: CGDirectDisplayID { displayFrame.id.rawValue }

    public subscript<Value>(dynamicMember path: KeyPath<DisplayFrame, Value>) -> Value { displayFrame[keyPath: path] }

    // --- [ENUMERATION]

    public enum Scope: Sendable {
        case active
        case online
        case at(CGPoint)
        case intersecting(CGRect)
    }

    public static var main: Self { Self(id: CGMainDisplayID()) }

    package init(id: CGDirectDisplayID) {
        let bounds = CGDisplayBounds(id)
        let mode = CGDisplayCopyDisplayMode(id)
        let pixels = mode.map { mode in CGSize(width: mode.pixelWidth, height: mode.pixelHeight) } ?? CGSize(width: CGDisplayPixelsWide(id), height: CGDisplayPixelsHigh(id))
        let points = mode.map { mode in CGFloat(mode.width) } ?? bounds.width
        self.init(
            displayFrame: DisplayFrame(display: id, bounds: bounds, scale: points > 0 ? pixels.width / points : 1), pixelSize: pixels,
            refreshInterval: mode.flatMap { mode in mode.refreshRate > 0 ? .seconds(1 / mode.refreshRate) : nil })
    }

    public static func list(_ scope: Scope = .active) throws(DesktopError) -> [Self] { try ids(scope).map(Self.init(id:)) }

    package static func ids(_ scope: Scope = .active) throws(DesktopError) -> [CGDirectDisplayID] {
        switch scope {
        case .active: try unsafe listed("CGGetActiveDisplayList", CGGetActiveDisplayList)
        case .online: try unsafe listed("CGGetOnlineDisplayList", CGGetOnlineDisplayList)
        case .at(let point): try unsafe listed("CGGetDisplaysWithPoint") { capacity, ids, count in unsafe CGGetDisplaysWithPoint(point, capacity, ids, count) }
        case .intersecting(let rect): try unsafe listed("CGGetDisplaysWithRect") { capacity, ids, count in unsafe CGGetDisplaysWithRect(rect, capacity, ids, count) }
        }
    }

    @MainActor public static func workAreas(bezelRadii: (@MainActor (CGDirectDisplayID) -> BezelRadii)? = nil) -> [WorkArea] {
        NSScreen.screens.compactMap { screen in screen.workArea(bezelRadii: bezelRadii) }
    }

    @MainActor package static func refreshIntervals() -> [CGDirectDisplayID: Duration] {
        Dictionary(
            NSScreen.screens.compactMap { screen in screen.cgDirectDisplayID.flatMap { id in screen.refreshInterval.map { interval in (id, interval) } } }, uniquingKeysWith: { first, _ in first })
    }

    private static func listed(
        _ subject: String, retries: Int = 3, _ query: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) throws(DesktopError) -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        let capacity = try unsafe query(0, nil, &count).checked(subject) { count == .max ? count : count + 1 }
        let ids = try unsafe [CGDirectDisplayID](unsafeUninitializedCapacity: Int(capacity)) { buffer, written throws(DesktopError) in
            var matched: UInt32 = 0
            written = try Int(unsafe query(capacity, buffer.baseAddress, &matched).checked(subject) { matched })
        }
        return switch (ids.count < Int(capacity) ? ids : nil, retries > 0 ? retries - 1 : nil) {
        case let (complete?, _): complete
        case let (nil, remaining?): try unsafe listed(subject, retries: remaining, query)
        case (nil, nil): throw .init(subject: subject, reason: .size(expected: Int(count), read: ids.count))
        }
    }

    // --- [ARRANGEMENT]

    package enum Traversal: Sendable {
        case forward
        case backward
    }

    package enum Order: Sendable {
        case rows
        case clockwise
    }

    package func neighbor(toward direction: DisplayDirection, in displays: some Collection<Self>, wraps: Bool = true) -> Self? {
        Self.matching(
            DisplayFrame.directionalTarget(from: displayFrame.id, direction: direction, in: displays.sorted { first, second in first.id < second.id }.map(\.displayFrame), wrap: wraps), in: displays)
    }

    package static func containing(_ frame: CGRect, in displays: some Collection<Self>) -> Self? {
        let usable = frame.isFiniteNonEmpty ? displays.filter(\.bounds.isFiniteNonEmpty) : []
        return usable.first { display in display.bounds.contains(frame) } ?? matching(DisplayFrame.greatestOverlap(for: frame, in: usable.map(\.displayFrame)), in: usable)
    }

    package static func containing(point: CGPoint, in displays: some Collection<Self>) -> Self? { matching(DisplayFrame.containing(point, in: displays.lazy.map(\.displayFrame)), in: displays) }

    package static func step(_ traversal: Traversal, from id: CGDirectDisplayID, in displays: some Collection<Self>, order: Order = .rows, wraps: Bool = true) -> Self? {
        let positioned = displays.filter(\.bounds.isFiniteNonEmpty)
        let ordered: [Self] =
            switch (order, positioned.count) {
            case (.clockwise, 3...): DisplayFrame.clockwise(positioned, bounds: \.bounds)
            case (.rows, _), (.clockwise, _): DisplayFrame.zOrdered(positioned, bounds: \.bounds)
            }
        let ring: [Self] =
            switch traversal {
            case .forward: ordered
            case .backward: ordered.reversed()
            }
        return ring.firstIndex { display in display.id == id }.flatMap { current in ring.dropFirst(current + 1).first ?? (wraps ? ring.first : nil) }
    }

    private static func matching(_ frame: DisplayFrame?, in displays: some Collection<Self>) -> Self? { frame.flatMap { frame in displays.first { display in display.id == frame.id.rawValue } } }

    // --- [RECONFIGURATION]

    private static let reconfiguration = Broadcast<Void>()

    private static let reconfigured: CGDisplayReconfigurationCallBack = { _, flags, _ in _ = (flags.contains(.beginConfigurationFlag) ? nil : flags).map { _ in reconfiguration.yield(()) } }

    package static func changes() throws(DesktopError) -> AsyncStream<Void> {
        try reconfiguration.stream(bufferingPolicy: .bufferingNewest(1)) { () throws(DesktopError) in
            try unsafe CGDisplayRegisterReconfigurationCallback(reconfigured, nil).checked("CGDisplayRegisterReconfigurationCallback") {
                { @Sendable in _ = unsafe CGDisplayRemoveReconfigurationCallback(reconfigured, nil) }
            }
        }
    }

    // --- [WORK_AREA]

    @MainActor public static func workAreaChanges(bezelRadii: (@MainActor @Sendable (CGDirectDisplayID) -> BezelRadii)? = nil) throws(DesktopError) -> AsyncStream<[WorkArea]> {
        let quartz = try changes()
        let center = NotificationCenter.default
        let (appKit, appKitChanged) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let token = center.addObserver(of: NSApplication.shared, for: .didChangeScreenParameters) { _ in appKitChanged.yield() }
        let (stream, snapshots) = AsyncStream.makeStream(of: [WorkArea].self, bufferingPolicy: .bufferingNewest(1))
        let observe = Task { @MainActor in
            defer {
                center.removeObserver(token)
                snapshots.finish()
            }
            await chain([()].async, merge(quartz, appKit)).map { _ in await workAreas(bezelRadii: bezelRadii) }.removeDuplicates().forEach { snapshot in
                _ = snapshots.yield(snapshot)
            }
        }
        snapshots.onTermination = { _ in observe.cancel() }
        return stream
    }

    @dynamicMemberLookup public struct WorkArea: Equatable, Sendable {
        public let displayFrame: DisplayFrame
        public let frame: CGRect
        public let safeAreaInsets: PaddingInsets
        public let auxiliaryTopLeftArea: CGRect?
        public let auxiliaryTopRightArea: CGRect?
        public let refreshInterval: Duration?

        package init(
            displayFrame: DisplayFrame, frame: CGRect, safeAreaInsets: PaddingInsets = .zero, auxiliaryTopLeftArea: CGRect? = nil, auxiliaryTopRightArea: CGRect? = nil,
            refreshInterval: Duration? = nil
        ) {
            (self.displayFrame, self.frame, self.safeAreaInsets) = (displayFrame, frame, safeAreaInsets)
            (self.auxiliaryTopLeftArea, self.auxiliaryTopRightArea, self.refreshInterval) = (auxiliaryTopLeftArea, auxiliaryTopRightArea, refreshInterval)
        }

        public var id: CGDirectDisplayID { displayFrame.id.rawValue }

        public var toQuartz: CGAffineTransform { Self.flip(displayFrame.bounds, frame) }

        public var toAppKit: CGAffineTransform { toQuartz.inverted() }

        public var notchRect: CGRect? {
            switch (auxiliaryTopLeftArea, auxiliaryTopRightArea) {
            case let (left?, right?) where safeAreaInsets.top > 0 && right.minX > left.maxX:
                CGRect(x: left.maxX, y: displayFrame.bounds.minY, width: right.minX - left.maxX, height: safeAreaInsets.top)
            case (.some, .some), (nil, _), (.some, nil): nil
            }
        }

        public subscript<Value>(dynamicMember path: KeyPath<DisplayFrame, Value>) -> Value { displayFrame[keyPath: path] }

        fileprivate static func flip(_ bounds: CGRect, _ frame: CGRect) -> CGAffineTransform { CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: bounds.minX - frame.minX, ty: bounds.minY + frame.maxY) }
    }

    // --- [STAGE_MANAGER]

    package enum StageManager: Hashable, Sendable {
        case off
        case shown(DisplayDirection)
        case hidden(DisplayDirection)

        package static func current() -> Self {
            let manager = UserDefaults(suiteName: "com.apple.WindowManager")
            let side: DisplayDirection =
                switch UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation").flatMap(DisplayDirection.init(rawValue:)) {
                case .left: .right
                case .right, .up, .down, nil: .left
                }
            let edge: DisplayDirection? = manager?.bool(forKey: "GloballyEnabled") == true ? side : nil
            return edge.map { edge in manager?.bool(forKey: "AutoHide") == true ? .hidden(edge) : .shown(edge) } ?? .off
        }

        package func strip(width: Double) -> (edge: DisplayDirection, width: Double)? {
            switch self {
            case .shown(let edge): (edge, width)
            case .off, .hidden: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DisplayFrame {
    fileprivate init(display id: CGDirectDisplayID, bounds: CGRect, scale: Double, usableBounds: CGRect? = nil, bezelRadii: BezelRadii? = nil) {
        let millimeters = CGDisplayScreenSize(id)
        let identifier = unsafe CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        let uuid = identifier.flatMap { identifier in CFUUIDCreateString(nil, identifier).flatMap { spelling in UUID(uuidString: spelling as String) } }
        self.init(
            id: ID(rawValue: id), bounds: bounds, uuid: uuid, usableBounds: usableBounds, diagonalInches: millimeters.isPositiveFinite ? hypot(millimeters.width, millimeters.height) / 25.4 : 0,
            bezelRadii: bezelRadii, scale: scale, isMain: CGDisplayIsMain(id) != 0, isBuiltIn: CGDisplayIsBuiltin(id) != 0, isAsleep: CGDisplayIsAsleep(id) != 0, isOnline: CGDisplayIsOnline(id) != 0,
            rotation: CGDisplayRotation(id))
    }
}

extension NSScreen {
    package func workArea(bezelRadii: (@MainActor (CGDirectDisplayID) -> BezelRadii)? = nil) -> Display.WorkArea? {
        cgDirectDisplayID.flatMap { (id: CGDirectDisplayID) -> Display.WorkArea? in
            let (bounds, safe) = (CGDisplayBounds(id), safeAreaInsets)
            let toQuartz = Display.WorkArea.flip(bounds, frame)
            let unobscured = CGRect(x: frame.minX + safe.left, y: frame.minY + safe.bottom, width: max(0, frame.width - safe.left - safe.right), height: max(0, frame.height - safe.bottom - safe.top))
            let usable = visibleFrame.intersection(unobscured).applying(toQuartz).intersection(bounds)
            let quartz = { (area: CGRect?) -> CGRect? in area.flatMap { area in area.isFiniteNonEmpty ? area.applying(toQuartz) : nil } }
            let (topLeft, topRight) = (quartz(auxiliaryTopLeftArea), quartz(auxiliaryTopRightArea))
            return bounds.isFiniteNonEmpty && bounds.size == frame.size && usable.isFiniteNonEmpty
                ? Display.WorkArea(
                    displayFrame: DisplayFrame(display: id, bounds: bounds, scale: backingScaleFactor, usableBounds: usable, bezelRadii: bezelRadii?(id)), frame: frame,
                    safeAreaInsets: PaddingInsets(top: safe.top, bottom: safe.bottom, left: safe.left, right: safe.right), auxiliaryTopLeftArea: topLeft, auxiliaryTopRightArea: topRight,
                    refreshInterval: refreshInterval) : nil
        }
    }

    fileprivate var refreshInterval: Duration? { minimumRefreshInterval > 0 ? .seconds(minimumRefreshInterval) : nil }
}

extension CGError {
    fileprivate func checked<Value>(_ subject: String, _ value: () -> Value) throws(DesktopError) -> Value {
        switch self {
        case .success: value()
        case let failure: throw .init(subject: subject, reason: .graphics(GraphicsStatus(failure)))
        }
    }
}
