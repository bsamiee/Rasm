internal import Algorithms
public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
internal import Encoding
public import Foundation
internal import Host
internal import MemberwiseInit
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct MenuBarClearance: Hashable, Sendable {
    public let displayID: Display.ID
    public let menuBarHeight: Double
    public let leftOccupiedMaxX: Double
    public let rightOccupiedMinX: Double
    public let notch: Range<Double>?

    public init(displayID: Display.ID, menuBarHeight: Double, leftOccupiedMaxX: Double, rightOccupiedMinX: Double, notch: Range<Double>? = nil) {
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

@DefaultedCodable @MemberwiseInit(.public) public struct BezelRadii: Hashable, Sendable {
    public static let zero = Self()

    public var topLeading: Double = 0
    public var topTrailing: Double = 0
    public var bottomLeading: Double = 0
    public var bottomTrailing: Double = 0

    public static func uniform(_ radius: Double) -> Self { Self(topLeading: radius, topTrailing: radius, bottomLeading: radius, bottomTrailing: radius) }
}

@MemberwiseInit(.public) @dynamicMemberLookup public struct Display: Codable, Hashable, Identifiable, Sendable {
    public enum Scope: Sendable {
        case active
        case online
        case at(CGPoint)
        case intersecting(CGRect)
    }

    @MemberwiseInit(.public) public struct Mode: Codable, Hashable, Identifiable, Sendable {
        public let id: Int32
        public let size: CGSize
        public let pixelSize: CGSize
        @Init(default: nil) public let refreshInterval: Duration?
        @Init(default: true) public let isUsableForDesktop: Bool
    }

    @MemberwiseInit(.public) public struct Model: Codable, Hashable, Sendable {
        public let vendor: UInt32
        public let product: UInt32
        @Init(default: nil) public let serialNumber: UInt32?
    }

    @MemberwiseInit(.public) public struct SystemTiling: Codable, Hashable, OptionSet, Sendable {
        public static let edges = Self(rawValue: 1 << 0)
        public static let top = Self(rawValue: 1 << 1)
        public static let optionKey = Self(rawValue: 1 << 2)
        public static let missionControlAtTop = Self(rawValue: 1 << 3)

        public let rawValue: Int
    }

    public enum Change: Sendable {
        case mode(Mode, on: ID)
        case origin(CGPoint, of: ID)
        case mirror(ID, of: ID?)
    }

    public struct Configuration: Codable, Hashable, Identifiable, Sendable {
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
        public let mirroredID: ID?
        public let model: Model?

        public init(
            id: ID, bounds: CGRect, uuid: UUID? = nil, scale: Double = 1, pixelSize: CGSize? = nil, refreshInterval: Duration? = nil, diagonalInches: Double = 0, rotation: Double = 0,
            isMain: Bool = false, isBuiltIn: Bool = false, isAsleep: Bool = false, isOnline: Bool = true, mirroredID: ID? = nil, model: Model? = nil
        ) {
            (self.id, self.uuid, self.bounds, self.scale) = (id, uuid ?? id.unregisteredUUID, bounds, scale)
            self.pixelSize = pixelSize ?? CGSize(width: bounds.width * scale, height: bounds.height * scale)
            (self.refreshInterval, self.diagonalInches, self.rotation, self.mirroredID, self.model) = (refreshInterval, diagonalInches, rotation, mirroredID, model)
            (self.isMain, self.isBuiltIn, self.isAsleep, self.isOnline) = (isMain, isBuiltIn, isAsleep, isOnline)
        }

        public init(reading id: ID, refreshInterval: Duration? = nil) {
            let (raw, bounds, mode) = (id.rawValue, id.bounds, id.mode)
            let (millimeters, vendor, serial, mirrored) = (CGDisplayScreenSize(raw), CGDisplayVendorNumber(raw), CGDisplaySerialNumber(raw), CGDisplayMirrorsDisplay(raw))
            let pixels = mode?.pixelSize ?? CGSize(width: CGDisplayPixelsWide(raw), height: CGDisplayPixelsHigh(raw))
            let points = mode?.size.width ?? bounds.width
            self.init(
                id: id, bounds: bounds, uuid: id.uuid, scale: points > 0 ? pixels.width / points : 1, pixelSize: pixels, refreshInterval: refreshInterval ?? mode?.refreshInterval,
                diagonalInches: millimeters.isPositiveFinite ? Measurement(value: hypot(millimeters.width, millimeters.height), unit: UnitLength.millimeters).converted(to: .inches).value : 0,
                rotation: CGDisplayRotation(raw), isMain: CGDisplayIsMain(raw) != 0, isBuiltIn: CGDisplayIsBuiltin(raw) != 0, isAsleep: id.isAsleep, isOnline: CGDisplayIsOnline(raw) != 0,
                mirroredID: mirrored == kCGNullDirectDisplay ? nil : ID(rawValue: mirrored),
                model: vendor == .max ? nil : Model(vendor: vendor, product: CGDisplayModelNumber(raw), serialNumber: [0, .max].contains(serial) ? nil : serial))
        }

        public var isUsable: Bool { !isAsleep && isOnline && bounds.isFiniteNonEmpty }

        public var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
    }

    fileprivate static let systemDefaults = Mutex((windowManager: UserDefaults(suiteName: "com.apple.WindowManager"), dock: UserDefaults(suiteName: "com.apple.dock")))
    private static let reconfiguration = Broadcast<Void>()

    public let configuration: Configuration
    public let usableBounds: CGRect
    @Init(default: nil) public let name: String?
    @Init(default: PaddingInsets.zero) public let safeAreaInsets: PaddingInsets
    @Init(default: nil) public let notch: CGRect?
    @Init(default: BezelRadii.zero) public let bezelRadii: BezelRadii
    @Init(default: nil) public let stageManagerEdge: Direction?
    @Init(.public) public package(set) var stageManagerExtent: Double? = nil
    @Init(default: SystemTiling()) public let systemTiling: SystemTiling

    public init(unobstructed configuration: Configuration) { self.init(configuration: configuration, usableBounds: configuration.bounds) }

    public var id: Configuration.ID { configuration.id }

    public subscript<Value>(dynamicMember path: KeyPath<Configuration, Value>) -> Value { configuration[keyPath: path] }

    // --- [READING]

    public static func ids(_ scope: Scope = .active, retries: Int = 3) throws(DesktopError) -> [ID] {
        switch scope {
        case .active: try unsafe listed(.activeDisplays, retries: retries, CGGetActiveDisplayList)
        case .online: try unsafe listed(.onlineDisplays, retries: retries, CGGetOnlineDisplayList)
        case .at(let point): try unsafe listed(.displaysAtPoint, retries: retries) { capacity, ids, count in unsafe CGGetDisplaysWithPoint(point, capacity, ids, count) }
        case .intersecting(let rect): try unsafe listed(.displaysInRect, retries: retries) { capacity, ids, count in unsafe CGGetDisplaysWithRect(rect, capacity, ids, count) }
        }
    }

    private static func listed(
        _ call: DesktopError.Call, retries: Int, _ query: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) throws(DesktopError) -> [ID] {
        var count: UInt32 = 0
        let capacity = try unsafe query(0, nil, &count).checked(call) { UInt32(clamping: Int(count) + 1) }
        let ids = try unsafe [CGDirectDisplayID](unsafeUninitializedCapacity: Int(capacity)) { buffer, written throws(DesktopError) in
            var matched: UInt32 = 0
            written = try Int(unsafe query(capacity, buffer.baseAddress, &matched).checked(call) { matched })
        }
        return switch ids.count {
        case ..<Int(capacity): ids.map(ID.init(rawValue:))
        case _ where retries > 0: try unsafe listed(call, retries: retries - 1, query)
        default: throw .size(call, expected: Int(count), read: ids.count)
        }
    }

    @MainActor public static func screens(bezelRadii: @MainActor (ID) -> BezelRadii = { _ in .zero }) -> [Self] {
        NSScreen.screens.compactMap { screen in screen.display(bezelRadii: screen.displayID.map(bezelRadii) ?? .zero) }
    }

    // --- [CHANGES]

    public static func apply(_ changes: [Change], lasting scope: CGConfigureOption = .forAppOnly) throws(DesktopError) {
        var opened: CGDisplayConfigRef?
        let transaction = try unsafe CGBeginDisplayConfiguration(&opened).checked(.beginConfiguration) { unsafe opened }
        let failure = changes.firstNonNil { change -> DesktopError? in
            do throws(DesktopError) {
                try unsafe change.configure(in: transaction)
                return nil
            } catch { return error }
        }
        switch failure {
        case let error?:
            _ = unsafe CGCancelDisplayConfiguration(transaction)
            throw error
        case nil: try unsafe CGCompleteDisplayConfiguration(transaction, scope).checked(.completeConfiguration) {}
        }
    }

    public static func reconfigurations() throws(DesktopError) -> AsyncStream<Void> {
        try reconfiguration.stream(bufferingPolicy: .bufferingNewest(1)) { () throws(DesktopError) in
            try unsafe CGDisplayRegisterReconfigurationCallback(reconfigured, nil).checked(.reconfigurationCallback) {
                let settings = systemDefaults.withLock { domains in
                    [\UserDefaults.stageManagerIsOn, \.stageManagerHidesStrip, \.tilesAtEdges, \.tilesAtTop, \.tilesWithOptionKey].compactMap { key in
                        domains.windowManager?.observe(key) { _, _ in reconfiguration.yield(()) }
                    } + [domains.dock?.observe(\.opensMissionControlAtTop) { _, _ in reconfiguration.yield(()) }].compactMap(\.self)
                }
                return { @Sendable in
                    settings.forEach { observation in observation.invalidate() }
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
        let screens = NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters)
        return chain([()].async, merge(try reconfigurations(), screens)).map { _ in await Self.screens(bezelRadii: bezelRadii) }.removeDuplicates()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display.Configuration {
    package func display(
        named name: String? = nil, frame: CGRect, visibleFrame: CGRect, safeAreaInsets safe: PaddingInsets = .zero, besideNotch areas: (left: CGRect, right: CGRect)? = nil,
        bezelRadii: BezelRadii = .zero, stageManagerEdge: Direction? = nil, systemTiling: Display.SystemTiling = []
    ) -> Display? {
        let usable = PaddingInsets(
            top: max(safe.top, frame.maxY - visibleFrame.maxY), bottom: max(safe.bottom, visibleFrame.minY - frame.minY), left: max(safe.left, visibleFrame.minX - frame.minX),
            right: max(safe.right, frame.maxX - visibleFrame.maxX)
        ).insetting(bounds)
        let notch = areas.flatMap { left, right in
            safe.top > 0 && right.minX > left.maxX ? CGRect(x: bounds.minX + left.maxX - frame.minX, y: bounds.minY, width: right.minX - left.maxX, height: safe.top) : nil
        }
        return bounds.isFiniteNonEmpty && usable.isFiniteNonEmpty
            ? Display(configuration: self, usableBounds: usable, name: name, safeAreaInsets: safe, notch: notch, bezelRadii: bezelRadii, stageManagerEdge: stageManagerEdge, systemTiling: systemTiling)
            : nil
    }
}

extension Tagged<Display, CGDirectDisplayID> {
    public static var main: Self { Self(rawValue: CGMainDisplayID()) }

    public init?(uuid: UUID) {
        switch CFUUIDCreateFromString(nil, uuid.uuidString as CFString).map({ identifier in CGDisplayGetDisplayIDFromUUID(identifier) }) {
        case kCGNullDirectDisplay, nil: return nil
        case let id?: self.init(rawValue: id)
        }
    }

    public var bounds: CGRect { CGDisplayBounds(rawValue) }

    public var isAsleep: Bool { CGDisplayIsAsleep(rawValue) != 0 }

    public var uuid: UUID {
        let identifier = unsafe CGDisplayCreateUUIDFromDisplayID(rawValue)?.takeRetainedValue()
        return identifier.flatMap { identifier in CFUUIDCreateString(nil, identifier) }.flatMap { spelling in UUID(uuidString: spelling as String) } ?? unregisteredUUID
    }

    fileprivate var unregisteredUUID: UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(rawValue >> 24), UInt8(rawValue >> 16 & 0xFF), UInt8(rawValue >> 8 & 0xFF), UInt8(rawValue & 0xFF)))
    }

    public var mode: Display.Mode? { CGDisplayCopyDisplayMode(rawValue).map(Display.Mode.init) }

    public var modes: [Display.Mode] { supportedModes.map(Display.Mode.init) }

    fileprivate var supportedModes: [CGDisplayMode] { CGDisplayCopyAllDisplayModes(rawValue, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] ?? [] }

    @MainActor public var screen: NSScreen? { NSScreen.screens.first { screen in screen.displayID == self } }
}

extension Display.Mode {
    fileprivate init(_ mode: CGDisplayMode) {
        self.init(
            id: mode.ioDisplayModeID, size: CGSize(width: mode.width, height: mode.height), pixelSize: CGSize(width: mode.pixelWidth, height: mode.pixelHeight),
            refreshInterval: mode.refreshRate > 0 ? .seconds(1 / mode.refreshRate) : nil, isUsableForDesktop: mode.isUsableForDesktopGUI())
    }
}

extension Display.Change {
    fileprivate func configure(in transaction: CGDisplayConfigRef?) throws(DesktopError) {
        switch self {
        case .mode(let mode, let id):
            switch id.supportedModes.first(where: { supported in supported.ioDisplayModeID == mode.id }) {
            case let supported?: try unsafe CGConfigureDisplayWithDisplayMode(transaction, id.rawValue, supported, nil).checked(.configureMode) {}
            case nil: throw .unsupported(mode, on: id)
            }
        case .origin(let point, let id):
            switch (Int32(exactly: point.x.rounded()), Int32(exactly: point.y.rounded())) {
            case (let x?, let y?): try unsafe CGConfigureDisplayOrigin(transaction, id.rawValue, x, y).checked(.configureOrigin) {}
            case (nil, _), (_, nil): throw .graphics(.configureOrigin, GraphicsStatus(.rangeCheck))
            }
        case .mirror(let id, let source): try unsafe CGConfigureDisplayMirrorOfDisplay(transaction, id.rawValue, source?.rawValue ?? kCGNullDirectDisplay).checked(.configureMirror) {}
        }
    }
}

extension NSScreen {
    public var displayID: Display.ID? { cgDirectDisplayID.map(Display.ID.init(rawValue:)) }

    public func display(bezelRadii: BezelRadii = .zero) -> Display? {
        displayID.flatMap { id in
            let safe = safeAreaInsets
            let (stageManagerEdge, systemTiling) = Display.systemDefaults.withLock { domains in
                (
                    domains.windowManager?.stageManagerEdge(besideDock: domains.dock),
                    Display.SystemTiling(windowManager: domains.windowManager, dock: domains.dock, separateSpaces: NSScreen.screensHaveSeparateSpaces)
                )
            }
            return Display.Configuration(reading: id, refreshInterval: minimumRefreshInterval > 0 ? .seconds(minimumRefreshInterval) : nil).display(
                named: localizedName, frame: frame, visibleFrame: visibleFrame, safeAreaInsets: PaddingInsets(top: safe.top, bottom: safe.bottom, left: safe.left, right: safe.right),
                besideNotch: auxiliaryTopLeftArea.flatMap { left in auxiliaryTopRightArea.map { right in (left, right) } }, bezelRadii: bezelRadii, stageManagerEdge: stageManagerEdge,
                systemTiling: systemTiling)
        }
    }
}

extension Display.SystemTiling {
    package init(windowManager: UserDefaults?, dock: UserDefaults?, separateSpaces: Bool) {
        let answers: [(option: Self, isOn: Bool?)] = [
            (.edges, windowManager?.tilesAtEdges), (.top, windowManager?.tilesAtTop), (.optionKey, windowManager?.tilesWithOptionKey), (.missionControlAtTop, dock?.opensMissionControlAtTop)
        ]
        let active = Self(answers.compactMap { answer in answer.isOn == false ? nil : answer.option })
        self = separateSpaces ? active : active.intersection(.missionControlAtTop)
    }
}

extension UserDefaults {
    @objc(GloballyEnabled) fileprivate dynamic var stageManagerIsOn: Bool { bool(forKey: #keyPath(UserDefaults.stageManagerIsOn)) }
    @objc(AutoHide) fileprivate dynamic var stageManagerHidesStrip: Bool { bool(forKey: #keyPath(UserDefaults.stageManagerHidesStrip)) }
    @objc(EnableTilingByEdgeDrag) fileprivate dynamic var tilesAtEdges: Bool { object(forKey: #keyPath(UserDefaults.tilesAtEdges)) as? Bool ?? true }
    @objc(EnableTopTilingByEdgeDrag) fileprivate dynamic var tilesAtTop: Bool { object(forKey: #keyPath(UserDefaults.tilesAtTop)) as? Bool ?? true }
    @objc(EnableTilingOptionAccelerator) fileprivate dynamic var tilesWithOptionKey: Bool { object(forKey: #keyPath(UserDefaults.tilesWithOptionKey)) as? Bool ?? true }
    @objc(enterMissionControlByTopWindowDrag) fileprivate dynamic var opensMissionControlAtTop: Bool { object(forKey: #keyPath(UserDefaults.opensMissionControlAtTop)) as? Bool ?? true }

    fileprivate func stageManagerEdge(besideDock dock: UserDefaults?) -> Direction? {
        let edge = dock?.string(forKey: "orientation").flatMap(Direction.init(rawValue:))
        return switch (stageManagerIsOn && !stageManagerHidesStrip, edge) {
        case (false, _): nil
        case (true, let edge?) where edge.axis == .horizontal: edge.opposite
        case (true, _): Locale.preferredLocales.first?.language.characterDirection == .rightToLeft ? .right : .left
        }
    }
}

extension CGError {
    fileprivate func checked<Value>(_ call: DesktopError.Call, _ value: () -> Value) throws(DesktopError) -> Value {
        switch self {
        case .success: value()
        case let failure: throw .graphics(call, GraphicsStatus(failure))
        }
    }
}
