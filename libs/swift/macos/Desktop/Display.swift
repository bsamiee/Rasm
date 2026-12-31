internal import Algorithms
public import AppKit
public import CasePaths
internal import ColorSync
internal import CoreFoundation
public import CoreGraphics
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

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

        public var scale: Double { pixelSize.scale(across: size.width) }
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

    @CasePathable public enum Change: Sendable {
        case mode(Mode, on: ID)
        case origin(CGPoint, of: ID)
        case mirror(ID, of: ID?)
    }

    public struct Configuration: Codable, Hashable, Identifiable, Sendable {
        private enum CodingKeys: CodingKey {
            case id, registeredUUID, bounds, scale, pixelSize, refreshInterval, diagonalInches, rotation, isMain, isBuiltIn, isAsleep, isOnline, isActive, mirroredID, model, mode
            case reportedSizeMillimeters
        }

        public let id: Tagged<Display, CGDirectDisplayID>
        public let registeredUUID: UUID?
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
        public let mode: Mode?
        public let reportedSizeMillimeters: CGSize?
        public let isActive: Bool
        private var attachment: UUID? = nil

        public init(
            id: ID, bounds: CGRect, uuid: UUID? = nil, scale: Double = 1, pixelSize: CGSize? = nil, refreshInterval: Duration? = nil, diagonalInches: Double? = nil, rotation: Double = 0,
            isMain: Bool = false, isBuiltIn: Bool = false, isAsleep: Bool = false, isOnline: Bool = true, mirroredID: ID? = nil, model: Model? = nil, mode: Mode? = nil,
            reportedSizeMillimeters: CGSize? = nil, isActive: Bool = true
        ) {
            let reported = reportedSizeMillimeters.flatMap { size in size.isPositiveFinite ? size : nil }
            let measured = reported.map { size in Measurement(value: hypot(size.width, size.height), unit: UnitLength.millimeters).converted(to: .inches).value }
            (self.id, registeredUUID, self.bounds, self.rotation, self.mirroredID, self.model, self.mode) = (id, uuid, bounds, rotation, mirroredID, model, mode)
            self.scale = mode?.scale ?? scale
            self.pixelSize = mode?.pixelSize ?? pixelSize ?? CGSize(width: bounds.width * scale, height: bounds.height * scale)
            self.refreshInterval = mode.map(\.refreshInterval) ?? refreshInterval
            (self.reportedSizeMillimeters, self.diagonalInches) = (reported, diagonalInches ?? measured ?? 0)
            (self.isMain, self.isBuiltIn, self.isAsleep, self.isOnline, self.isActive) = (isMain, isBuiltIn, isAsleep, isOnline, isActive)
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let (uuid, mirroredID, model, mode): (UUID?, ID?, Model?, Mode?) = try (
                fields.decode(forKey: .registeredUUID), fields.decode(forKey: .mirroredID), fields.decode(forKey: .model), fields.decode(forKey: .mode)
            )
            let (pixelSize, refreshInterval, diagonalInches, reported): (CGSize, Duration?, Double, CGSize?) = try (
                fields.decode(forKey: .pixelSize), fields.decode(forKey: .refreshInterval), fields.decode(forKey: .diagonalInches), fields.decode(forKey: .reportedSizeMillimeters)
            )
            let (isMain, isBuiltIn, isAsleep, isOnline, isActive): (Bool, Bool, Bool, Bool, Bool) = try (
                fields.decode(forKey: .isMain), fields.decode(forKey: .isBuiltIn), fields.decode(forKey: .isAsleep), fields.decode(forKey: .isOnline), fields.decode(forKey: .isActive)
            )
            try self.init(
                id: fields.decode(forKey: .id), bounds: fields.decode(forKey: .bounds), uuid: uuid, scale: fields.decode(forKey: .scale), pixelSize: pixelSize, refreshInterval: refreshInterval,
                diagonalInches: diagonalInches, rotation: fields.decode(forKey: .rotation), isMain: isMain, isBuiltIn: isBuiltIn, isAsleep: isAsleep, isOnline: isOnline, mirroredID: mirroredID,
                model: model, mode: mode, reportedSizeMillimeters: reported, isActive: isActive)
        }

        public init(reading id: ID) {
            self = DisplayObservation.system.sampling(id) { attachment in Self(measuring: id, attachment: attachment) } ?? Self(id: id, bounds: .zero, isOnline: false, isActive: false)
        }

        fileprivate init(measuring id: ID, attachment: UUID?) {
            let (raw, bounds, mode) = (id.rawValue, id.bounds, id.mode)
            let pixels = mode?.pixelSize ?? id.pixelSize
            let (vendor, serial, source) = (CGDisplayVendorNumber(raw), CGDisplaySerialNumber(raw), CGDisplayMirrorsDisplay(raw))
            self.init(
                id: id, bounds: bounds, uuid: id.registration, scale: pixels.scale(across: bounds.width), pixelSize: pixels, rotation: CGDisplayRotation(raw), isMain: CGDisplayIsMain(raw) != 0,
                isBuiltIn: CGDisplayIsBuiltin(raw) != 0, isAsleep: id.isAsleep, isOnline: CGDisplayIsOnline(raw) != 0, mirroredID: source == kCGNullDirectDisplay ? nil : ID(rawValue: source),
                model: vendor == .max ? nil : Model(vendor: vendor, product: CGDisplayModelNumber(raw), serialNumber: [0, .max].contains(serial) ? nil : serial), mode: mode,
                reportedSizeMillimeters: CGDisplayScreenSize(raw), isActive: CGDisplayIsActive(raw) != 0)
            self.attachment = attachment
        }

        public var uuid: UUID { registeredUUID ?? attachment ?? id.unregisteredUUID }
        public var isUsable: Bool { isActive && isOnline && !isAsleep && bounds.isFiniteNonEmpty }
        public var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }

        package var hasAttachment: Bool { attachment != nil }
        package var isCurrentAttachment: Bool { attachment.map { attachment in DisplayObservation.system.isAttached(attachment, to: id) } ?? false }
    }

    public let configuration: Configuration
    public let usableBounds: CGRect
    @Init(default: nil) public let name: String?
    @Init(default: PaddingInsets.zero) public let safeAreaInsets: PaddingInsets
    @Init(default: nil) public let notch: CGRect?
    @Init(default: BezelRadii.zero) public let bezelRadii: BezelRadii
    @Init(default: nil) public let stageManagerEdge: Direction?
    @Init(.public) public package(set) var stageManagerExtent: Double? = nil
    @Init(default: SystemTiling()) public let systemTiling: SystemTiling
    @Init(default: nil) public let appKitFrame: CGRect?
    @Init(default: nil) public let backingScaleFactor: CGFloat?
    @Init(default: nil) public let minimumRefreshInterval: Duration?

    public init(unobstructed configuration: Configuration) { self.init(configuration: configuration, usableBounds: configuration.bounds) }

    public var id: Configuration.ID { configuration.id }
    public var refreshInterval: Duration? { minimumRefreshInterval ?? configuration.refreshInterval }

    public var quartzToAppKit: CGAffineTransform? {
        appKitFrame.flatMap { frame in
            let bounds = configuration.bounds
            return frame.isFiniteNonEmpty && bounds.isFiniteNonEmpty && frame.size == bounds.size
                ? CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: frame.minX - bounds.minX, ty: frame.maxY + bounds.minY) : nil
        }
    }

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

    @MainActor public static func screens(bezelRadii: @MainActor (ID) -> BezelRadii = { _ in .zero }) -> [Self] {
        let preferences = DisplayObservation.system.preferences
        return NSScreen.screens.compactMap { screen in screen.display(under: preferences, bezelRadii: bezelRadii) }
    }

    static func listed(_ call: DesktopError.Call, retries: Int, _ query: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError) throws(DesktopError) -> [ID] {
        try (0...max(0, retries)).firstNonNil { attempt -> Result<[ID], DesktopError>? in
            let reading = Result { () throws(DesktopError) -> [ID] in
                var count: UInt32 = 0
                let capacity = try unsafe query(0, nil, &count).checked(call) { UInt32(clamping: Int(count) + 1) }
                let ids = try unsafe [CGDirectDisplayID](unsafeUninitializedCapacity: Int(capacity)) { buffer, written throws(DesktopError) in
                    var matched: UInt32 = 0
                    written = try unsafe query(capacity, buffer.baseAddress, &matched).checked(call) { Int(min(capacity, matched)) }
                }
                try DesktopError.require(ids.count < Int(capacity), .size(call, expected: Int(count), read: ids.count))
                return ids.map(ID.init(rawValue:))
            }
            return switch reading {
            case .failure(.size) where attempt < retries: nil
            default: reading
            }
        }?.get() ?? []
    }

    // --- [CONFIGURATION]

    public static func apply(_ changes: [Change], lasting scope: CGConfigureOption = .forAppOnly) throws(DesktopError) {
        let modes = Dictionary(uniqueKeysWithValues: Set(changes.compactMap { change in change[case: \.mode]?.on }).map { id in (id, id.supportedModes) })
        try unsafe apply(
            changes,
            begin: { () throws(DesktopError) in
                var opened: CGDisplayConfigRef?
                return try unsafe CGBeginDisplayConfiguration(&opened).checked(.beginConfiguration) { unsafe opened }
            }, stage: { change, transaction throws(DesktopError) in try unsafe change.configure(in: transaction, modes: modes) },
            cancel: { transaction in unsafe CGCancelDisplayConfiguration(transaction) }, complete: { transaction in unsafe CGCompleteDisplayConfiguration(transaction, scope) })
    }

    static func apply<Transaction>(
        _ changes: [Change], begin: () throws(DesktopError) -> Transaction, stage: (Change, Transaction) throws(DesktopError) -> Void, cancel: (Transaction) -> CGError,
        complete: (Transaction) -> CGError
    ) throws(DesktopError) {
        switch changes.count {
        case 0: return
        default:
            let transaction = try begin()
            do throws(DesktopError) { try changes.forEach { change throws(DesktopError) in try stage(change, transaction) } } catch {
                let status = cancel(transaction)
                throw status == .success ? error : .cancellationFailed(error, GraphicsStatus(status))
            }
            try complete(transaction).checked(.completeConfiguration) {}
        }
    }
}

extension Display.Mode {
    fileprivate init(_ mode: CGDisplayMode) {
        self.init(
            id: mode.ioDisplayModeID, size: CGSize(width: mode.width, height: mode.height), pixelSize: CGSize(width: mode.pixelWidth, height: mode.pixelHeight),
            refreshInterval: mode.refreshRate.isFinite && mode.refreshRate > 0 ? .seconds(1 / mode.refreshRate) : nil, isUsableForDesktop: mode.isUsableForDesktopGUI())
    }
}

extension Display.Change {
    fileprivate func configure(in transaction: CGDisplayConfigRef?, modes: [Display.ID: [CGDisplayMode]]) throws(DesktopError) {
        switch self {
        case .mode(let mode, let id):
            let supported = try DesktopError.require(modes[id]?.first { supported in Display.Mode(supported) == mode }, or: .unsupported(mode, on: id))
            try unsafe CGConfigureDisplayWithDisplayMode(transaction, id.rawValue, supported, nil).checked(.configureMode) {}
        case .origin(let point, let id):
            let (x, y) = try (
                DesktopError.require(Int32(exactly: point.x.rounded()), or: .graphics(.configureOrigin, GraphicsStatus(.rangeCheck))),
                DesktopError.require(Int32(exactly: point.y.rounded()), or: .graphics(.configureOrigin, GraphicsStatus(.rangeCheck)))
            )
            try unsafe CGConfigureDisplayOrigin(transaction, id.rawValue, x, y).checked(.configureOrigin) {}
        case .mirror(let id, let source): try unsafe CGConfigureDisplayMirrorOfDisplay(transaction, id.rawValue, source?.rawValue ?? kCGNullDirectDisplay).checked(.configureMirror) {}
        }
    }
}

extension Display.Configuration {
    package func display(
        named name: String? = nil, frame: CGRect, visibleFrame: CGRect, safeAreaInsets safe: PaddingInsets = .zero, besideNotch areas: (left: CGRect, right: CGRect)? = nil,
        bezelRadii: BezelRadii = .zero, stageManagerEdge: Direction? = nil, systemTiling: Display.SystemTiling = [], backingScaleFactor: CGFloat? = nil, minimumRefreshInterval: Duration? = nil
    ) -> Display? {
        let usable = PaddingInsets(
            top: max(safe.top, frame.maxY - visibleFrame.maxY), bottom: max(safe.bottom, visibleFrame.minY - frame.minY), left: max(safe.left, visibleFrame.minX - frame.minX),
            right: max(safe.right, frame.maxX - visibleFrame.maxX)
        ).insetting(bounds)
        let notch = areas.flatMap { left, right in
            safe.top > 0 && right.minX > left.maxX ? CGRect(x: bounds.minX + left.maxX - frame.minX, y: bounds.minY, width: right.minX - left.maxX, height: safe.top) : nil
        }
        return bounds.isFiniteNonEmpty && usable.isFiniteNonEmpty
            ? Display(
                configuration: self, usableBounds: usable, name: name, safeAreaInsets: safe, notch: notch, bezelRadii: bezelRadii, stageManagerEdge: stageManagerEdge, systemTiling: systemTiling,
                appKitFrame: frame, backingScaleFactor: backingScaleFactor, minimumRefreshInterval: minimumRefreshInterval) : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Tagged<Display, CGDirectDisplayID> {
    public init?(uuid: UUID) {
        switch CFUUIDCreateFromString(nil, uuid.uuidString as CFString).map({ identifier in Self(rawValue: CGDisplayGetDisplayIDFromUUID(identifier)) }) {
        case let candidate? where candidate.rawValue != kCGNullDirectDisplay && candidate.registeredUUID == uuid: self = candidate
        case .some, nil: return nil
        }
    }

    public static var main: Self { Self(rawValue: CGMainDisplayID()) }

    public var bounds: CGRect { CGDisplayBounds(rawValue) }
    public var isAsleep: Bool { CGDisplayIsAsleep(rawValue) != 0 }
    public var registeredUUID: UUID? { DisplayObservation.system.sampling(self) { _ in registration } }
    public var uuid: UUID { DisplayObservation.system.sampling(self) { attachment in registration ?? attachment } ?? unregisteredUUID }
    public var mode: Display.Mode? { CGDisplayCopyDisplayMode(rawValue).map(Display.Mode.init) }
    public var modes: [Display.Mode] { supportedModes.map(Display.Mode.init) }

    @MainActor public var screen: NSScreen? { NSScreen.screens.first { screen in screen.displayID == self } }

    package var scale: Double { mode?.scale ?? pixelSize.scale(across: bounds.width) }

    fileprivate var registration: UUID? { unsafe CGDisplayCreateUUIDFromDisplayID(rawValue).map { registered in UUID(unsafe registered.takeRetainedValue()) } }
    fileprivate var supportedModes: [CGDisplayMode] { CGDisplayCopyAllDisplayModes(rawValue, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] ?? [] }
    fileprivate var pixelSize: CGSize { CGSize(width: CGDisplayPixelsWide(rawValue), height: CGDisplayPixelsHigh(rawValue)) }

    fileprivate var unregisteredUUID: UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(rawValue >> 24), UInt8(rawValue >> 16 & 0xFF), UInt8(rawValue >> 8 & 0xFF), UInt8(rawValue & 0xFF)))
    }
}

extension CGSize {
    fileprivate func scale(across points: CGFloat) -> Double {
        let ratio = width / points
        return ratio.isFinite && ratio > 0 ? ratio : 1
    }
}

extension NSScreen {
    public var displayID: Display.ID? { cgDirectDisplayID.map(Display.ID.init(rawValue:)) }

    @MainActor public func display(bezelRadii: BezelRadii = .zero) -> Display? { display(under: DisplayObservation.system.preferences) { _ in bezelRadii } }

    @MainActor fileprivate func display(under preferences: (stageManagerEdge: Direction?, systemTiling: Display.SystemTiling), bezelRadii: @MainActor (Display.ID) -> BezelRadii) -> Display? {
        displayID.flatMap { id in
            DisplayObservation.system.sampling(id) { attachment in
                let safe = safeAreaInsets
                return Display.Configuration(measuring: id, attachment: attachment).display(
                    named: localizedName, frame: frame, visibleFrame: visibleFrame, safeAreaInsets: PaddingInsets(top: safe.top, bottom: safe.bottom, left: safe.left, right: safe.right),
                    besideNotch: auxiliaryTopLeftArea.flatMap { left in auxiliaryTopRightArea.map { right in (left, right) } }, bezelRadii: bezelRadii(id),
                    stageManagerEdge: preferences.stageManagerEdge, systemTiling: preferences.systemTiling, backingScaleFactor: backingScaleFactor > 0 ? backingScaleFactor : nil,
                    minimumRefreshInterval: minimumRefreshInterval > 0 ? .seconds(minimumRefreshInterval) : nil)
            }
        }
    }
}

extension CGError {
    func checked<Value>(_ call: DesktopError.Call, _ value: () -> Value) throws(DesktopError) -> Value {
        switch self {
        case .success: value()
        case let failure: throw .graphics(call, GraphicsStatus(failure))
        }
    }
}
