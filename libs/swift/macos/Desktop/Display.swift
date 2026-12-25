internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
public import Foundation
internal import Host
internal import MemberwiseInit
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct MenuBarClearance: Hashable, Sendable {
    public let displayID: CGDirectDisplayID
    public let menuBarHeight: Double
    public let leftOccupiedMaxX: Double
    public let rightOccupiedMinX: Double
    public let notch: Range<Double>?

    public init(displayID: CGDirectDisplayID, menuBarHeight: Double, leftOccupiedMaxX: Double, rightOccupiedMinX: Double, notch: Range<Double>? = nil) {
        self.displayID = displayID
        self.menuBarHeight = max(0, menuBarHeight)
        self.leftOccupiedMaxX = leftOccupiedMaxX
        self.rightOccupiedMinX = max(leftOccupiedMaxX, rightOccupiedMinX)
        self.notch = notch
    }

    public var clearSpans: [Range<Double>] { Array(RangeSet(leftOccupiedMaxX..<rightOccupiedMinX).subtracting(notch.map(RangeSet.init) ?? RangeSet()).ranges) }

    public var clearSpan: Range<Double>? { clearSpans.max { first, second in first.upperBound - first.lowerBound < second.upperBound - second.lowerBound } }

    public var unobstructedWidth: Double { clearSpan.map { span in span.upperBound - span.lowerBound } ?? 0 }
}

@MemberwiseInit(.public) public struct BezelRadii: Codable, Hashable, Sendable {
    public static let zero = uniform(0)

    public let topLeading: Double
    public let topTrailing: Double
    public let bottomLeading: Double
    public let bottomTrailing: Double

    public static func uniform(_ radius: Double) -> Self { Self(topLeading: radius, topTrailing: radius, bottomLeading: radius, bottomTrailing: radius) }
}

@dynamicMemberLookup public struct Display: Codable, Hashable, Identifiable, Sendable {
    public struct Configuration: Codable, Hashable, Identifiable, Sendable {
        public enum Scope: Sendable {
            case active
            case online
            case at(CGPoint)
            case intersecting(CGRect)
        }

        public let id: Tagged<Display, CGDirectDisplayID>
        public let uuid: UUID
        public let bounds: CGRect
        public let scale: Double
        public let pixelSize: CGSize
        public let refreshInterval: Duration?
        public let diagonalInches: Double
        public let rotation: Double
        public let isMain: Bool
        public let isBuiltIn: Bool
        public let isAsleep: Bool
        public let isOnline: Bool

        public init(
            id: ID, bounds: CGRect, uuid: UUID? = nil, scale: Double = 1, pixelSize: CGSize? = nil, refreshInterval: Duration? = nil, diagonalInches: Double = 0, rotation: Double = 0,
            isMain: Bool = false, isBuiltIn: Bool = false, isAsleep: Bool = false, isOnline: Bool = true
        ) {
            let raw = id.rawValue
            (self.id, self.bounds, self.scale) = (id, bounds, scale)
            self.uuid = uuid ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(raw >> 24), UInt8(raw >> 16 & 0xFF), UInt8(raw >> 8 & 0xFF), UInt8(raw & 0xFF)))
            self.pixelSize = pixelSize ?? CGSize(width: bounds.width * scale, height: bounds.height * scale)
            (self.refreshInterval, self.diagonalInches, self.rotation) = (refreshInterval, diagonalInches, rotation)
            (self.isMain, self.isBuiltIn, self.isAsleep, self.isOnline) = (isMain, isBuiltIn, isAsleep, isOnline)
        }

        fileprivate init(reading id: CGDirectDisplayID, refreshInterval: Duration? = nil) {
            let (bounds, mode, millimeters) = (CGDisplayBounds(id), CGDisplayCopyDisplayMode(id), CGDisplayScreenSize(id))
            let pixels = mode.map { mode in CGSize(width: mode.pixelWidth, height: mode.pixelHeight) } ?? CGSize(width: CGDisplayPixelsWide(id), height: CGDisplayPixelsHigh(id))
            let points = mode.map { mode in CGFloat(mode.width) } ?? bounds.width
            let diagonal = millimeters.isPositiveFinite ? Measurement(value: Double(hypot(millimeters.width, millimeters.height)), unit: UnitLength.millimeters).converted(to: .inches).value : 0
            let identifier = unsafe CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
            self.init(
                id: ID(rawValue: id), bounds: bounds, uuid: identifier.flatMap { identifier in CFUUIDCreateString(nil, identifier) }.flatMap { spelling in UUID(uuidString: spelling as String) },
                scale: points > 0 ? pixels.width / points : 1, pixelSize: pixels,
                refreshInterval: refreshInterval ?? mode.flatMap { mode in mode.refreshRate > 0 ? .seconds(1 / mode.refreshRate) : nil }, diagonalInches: diagonal, rotation: CGDisplayRotation(id),
                isMain: CGDisplayIsMain(id) != 0, isBuiltIn: CGDisplayIsBuiltin(id) != 0, isAsleep: CGDisplayIsAsleep(id) != 0, isOnline: CGDisplayIsOnline(id) != 0)
        }

        public var isUsable: Bool { !isAsleep && isOnline && bounds.isFiniteNonEmpty }

        public var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }

        // --- [READING]

        public static var main: Self { Self(reading: CGMainDisplayID()) }

        public static func list(_ scope: Scope = .active) throws(DesktopError) -> [Self] {
            let ids: [CGDirectDisplayID] =
                switch scope {
                case .active: try unsafe listed(.activeDisplays, CGGetActiveDisplayList)
                case .online: try unsafe listed(.onlineDisplays, CGGetOnlineDisplayList)
                case .at(let point): try unsafe listed(.displaysAtPoint) { capacity, ids, count in unsafe CGGetDisplaysWithPoint(point, capacity, ids, count) }
                case .intersecting(let rect): try unsafe listed(.displaysInRect) { capacity, ids, count in unsafe CGGetDisplaysWithRect(rect, capacity, ids, count) }
                }
            return ids.map { id in Self(reading: id) }
        }

        private static func listed(
            _ call: DesktopError.Call, retries: Int = 3, _ query: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
        ) throws(DesktopError) -> [CGDirectDisplayID] {
            var count: UInt32 = 0
            let capacity = try unsafe query(0, nil, &count).checked(call) { count == .max ? count : count + 1 }
            let ids = try unsafe [CGDirectDisplayID](unsafeUninitializedCapacity: Int(capacity)) { buffer, written throws(DesktopError) in
                var matched: UInt32 = 0
                written = try Int(unsafe query(capacity, buffer.baseAddress, &matched).checked(call) { matched })
            }
            return switch (ids.count < Int(capacity) ? ids : nil, retries > 0 ? retries - 1 : nil) {
            case (let complete?, _): complete
            case (nil, let remaining?): try unsafe listed(call, retries: remaining, query)
            case (nil, nil): throw .init(.size(call, expected: Int(count), read: ids.count))
            }
        }
    }

    fileprivate static let windowManager = Mutex(UserDefaults(suiteName: "com.apple.WindowManager"))
    private static let reconfiguration = Broadcast<Void>()

    public let configuration: Configuration
    public let usableBounds: CGRect
    public let safeAreaInsets: PaddingInsets
    public let notch: CGRect?
    public let bezelRadii: BezelRadii
    public let stageManagerEdge: DisplayDirection?

    public init(
        configuration: Configuration, usableBounds: CGRect, safeAreaInsets: PaddingInsets = .zero, notch: CGRect? = nil, bezelRadii: BezelRadii = .zero, stageManagerEdge: DisplayDirection? = nil
    ) {
        (self.configuration, self.usableBounds, self.safeAreaInsets, self.notch, self.bezelRadii, self.stageManagerEdge) = (
            configuration, usableBounds, safeAreaInsets, notch, bezelRadii, stageManagerEdge
        )
    }

    public init(unobstructed configuration: Configuration) { self.init(configuration: configuration, usableBounds: configuration.bounds) }

    public var id: Configuration.ID { configuration.id }

    public subscript<Value>(dynamicMember path: KeyPath<Configuration, Value>) -> Value { configuration[keyPath: path] }

    @MainActor public static func screens(bezelRadii: @MainActor (ID) -> BezelRadii = { _ in .zero }) -> [Self] {
        NSScreen.screens.compactMap { screen in screen.display(bezelRadii: screen.cgDirectDisplayID.map { id in bezelRadii(ID(rawValue: id)) } ?? .zero) }
    }

    // --- [RECONFIGURATION]

    public static func reconfigurations() throws(DesktopError) -> AsyncStream<Void> {
        try reconfiguration.stream(bufferingPolicy: .bufferingNewest(1)) { () throws(DesktopError) in
            try unsafe CGDisplayRegisterReconfigurationCallback(reconfigured, nil).checked(.reconfigurationCallback) {
                let strip = windowManager.withLock { manager in
                    [\UserDefaults.stageManagerIsOn, \.stageManagerHidesStrip].compactMap { key in manager?.observe(key) { _, _ in reconfiguration.yield(()) } }
                }
                return { @Sendable in
                    strip.forEach { observation in observation.invalidate() }
                    _ = unsafe CGDisplayRemoveReconfigurationCallback(reconfigured, nil)
                }
            }
        }
    }

    private static let reconfigured: CGDisplayReconfigurationCallBack = { _, flags, _ in
        switch flags.intersection(.beginConfigurationFlag) {
        case []: reconfiguration.yield(())
        default: ()
        }
    }

    @MainActor public static func changes(bezelRadii: @escaping @MainActor @Sendable (ID) -> BezelRadii = { _ in .zero }) throws(DesktopError) -> some AsyncSequence<[Self], Never> & Sendable {
        let screens = NotificationCenter.default.stream { center, changed in [center.addObserver(of: NSApplication.shared, for: .didChangeScreenParameters) { _ in changed.yield() }] }
        return chain([()].async, merge(try reconfigurations(), screens)).map { _ in await Self.screens(bezelRadii: bezelRadii) }.removeDuplicates()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSScreen {
    public func display(bezelRadii: BezelRadii = .zero) -> Display? {
        cgDirectDisplayID.flatMap { id -> Display? in
            let configuration = Display.Configuration(reading: id, refreshInterval: minimumRefreshInterval > 0 ? .seconds(minimumRefreshInterval) : nil)
            let (bounds, safe) = (configuration.bounds, safeAreaInsets)
            let unobscured = CGRect(x: frame.minX + safe.left, y: frame.minY + safe.bottom, width: max(0, frame.width - safe.left - safe.right), height: max(0, frame.height - safe.bottom - safe.top))
            let usable = visibleFrame.intersection(unobscured).applying(.quartzToAppKit).intersection(bounds)
            let cutout = auxiliaryTopLeftArea.flatMap { left in auxiliaryTopRightArea.flatMap { right in safe.top > 0 && right.minX > left.maxX ? left.maxX..<right.minX : nil } }
            return bounds.isFiniteNonEmpty && bounds.size == frame.size && usable.isFiniteNonEmpty
                ? Display(
                    configuration: configuration, usableBounds: usable, safeAreaInsets: PaddingInsets(top: safe.top, bottom: safe.bottom, left: safe.left, right: safe.right),
                    notch: cutout.map { span in CGRect(x: span.lowerBound, y: bounds.minY, width: span.upperBound - span.lowerBound, height: safe.top) }, bezelRadii: bezelRadii,
                    stageManagerEdge: Display.windowManager.withLock { manager in manager?.stageManagerEdge }) : nil
        }
    }
}

extension UserDefaults {
    @objc(GloballyEnabled) fileprivate dynamic var stageManagerIsOn: Bool { bool(forKey: "GloballyEnabled") }
    @objc(AutoHide) fileprivate dynamic var stageManagerHidesStrip: Bool { bool(forKey: "AutoHide") }

    fileprivate var stageManagerEdge: DisplayDirection? {
        switch (stageManagerIsOn && !stageManagerHidesStrip, UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation"), Locale.current.language.characterDirection) {
        case (false, _, _): nil
        case (true, "left", _): .right
        case (true, "right", _): .left
        case (true, _, .rightToLeft): .right
        case (true, _, _): .left
        }
    }
}

extension CGError {
    fileprivate func checked<Value>(_ call: DesktopError.Call, _ value: () -> Value) throws(DesktopError) -> Value {
        switch self {
        case .success: value()
        case let failure: throw .init(.graphics(call, GraphicsStatus(failure)))
        }
    }
}
