internal import Algorithms
public import AppKit
public import CasePaths
internal import ColorSync
internal import CoreFoundation
public import CoreGraphics
internal import Encoding
public import Foundation
internal import IOKit.graphics
internal import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum Space: Sendable {}

@DefaultedCodable @MemberwiseInit(.public) public struct BezelRadii: Hashable, Sendable {
    public static let zero = Self()

    public var topLeft: CGSize = .zero
    public var topRight: CGSize = .zero
    public var bottomLeft: CGSize = .zero
    public var bottomRight: CGSize = .zero

    public static func uniform(_ radius: Double) -> Self {
        let corner = CGSize(width: radius, height: radius)
        return Self(topLeft: corner, topRight: corner, bottomLeft: corner, bottomRight: corner)
    }
}

@MemberwiseInit(.public) @dynamicMemberLookup public struct Display: Codable, Hashable, Identifiable, Sendable {
    public enum Scope: Sendable {
        case active
        case online
        case at(CGPoint)
        case intersecting(CGRect)
    }

    @MemberwiseInit(.public) public struct Mode: Codable, Hashable, Identifiable, Sendable {
        @MemberwiseInit(.public) public struct Flags: Codable, Hashable, OptionSet, Sendable {
            public static let safety = Self(rawValue: UInt32(kDisplayModeSafetyFlags))
            public static let alwaysShow = Self(rawValue: UInt32(kDisplayModeAlwaysShowFlag))
            public static let neverShow = Self(rawValue: UInt32(kDisplayModeNeverShowFlag))
            public static let notResize = Self(rawValue: UInt32(kDisplayModeNotResizeFlag))
            public static let requiresPan = Self(rawValue: UInt32(kDisplayModeRequiresPanFlag))
            public static let simulscan = Self(rawValue: UInt32(kDisplayModeSimulscanFlag))
            public static let notPreset = Self(rawValue: UInt32(kDisplayModeNotPresetFlag))
            public static let notGraphicsQuality = Self(rawValue: UInt32(kDisplayModeNotGraphicsQualityFlag))
            public static let validateAgainstDisplay = Self(rawValue: UInt32(kDisplayModeValidateAgainstDisplay))
            public static let acceleratorBacked = Self(rawValue: UInt32(kDisplayModeAcceleratorBackedFlag))
            public static let valid = Self(rawValue: UInt32(kDisplayModeValidFlag))
            public static let safe = Self(rawValue: UInt32(kDisplayModeSafeFlag))
            public static let `default` = Self(rawValue: UInt32(kDisplayModeDefaultFlag))
            public static let native = Self(rawValue: UInt32(kDisplayModeNativeFlag))
            public static let builtIn = Self(rawValue: UInt32(kDisplayModeBuiltInFlag))
            public static let interlaced = Self(rawValue: UInt32(kDisplayModeInterlacedFlag))
            public static let stretched = Self(rawValue: UInt32(kDisplayModeStretchedFlag))
            public static let television = Self(rawValue: UInt32(kDisplayModeTelevisionFlag))
            public static let mirroring = Self(rawValue: UInt32(kDisplayModeValidForMirroringFlag))
            public static let highResolution = Self(rawValue: UInt32(kDisplayModeValidForHiResFlag))
            public static let airPlay = Self(rawValue: UInt32(kDisplayModeValidForAirPlayFlag))

            public let rawValue: UInt32
        }

        public let id: Int32
        public let size: CGSize
        public let pixelSize: CGSize
        @Init(default: nil) public let refreshInterval: Duration?
        @Init(default: true) public let isUsableForDesktop: Bool
        @Init(default: nil) public let flags: Flags?

        public var scaleFactors: CGSize { pixelSize.scaleFactors(across: size) }
        public var scale: Double { scaleFactors.width }
    }

    @MemberwiseInit(.public) public struct Model: Codable, Hashable, Sendable {
        public let vendor: UInt32
        public let product: UInt32
        @Init(default: nil) public let serialNumber: UInt32?
    }

    @MemberwiseInit(.public) public struct MirrorSet: Codable, Hashable, Sendable {
        public let primaryID: ID
        @Init(default: false) public let isHardware: Bool
        @Init(default: false) public let isPermanent: Bool
    }

    @MemberwiseInit(.public) public struct Capabilities: Codable, Hashable, Sendable {
        public let maximumFramesPerSecond: Int
        public let maximumRefreshInterval: Duration?
        public let displayUpdateGranularity: Duration?
        public let colorSpace: CGColorSpace?
        public let supportsDisplayP3: Bool
        @Init(default: false) public let supportsSRGB: Bool
        public let currentHeadroom: Double
        public let potentialHeadroom: Double
        public let referenceHeadroom: Double
        public let supportsMultiTouch: Bool

        @MainActor public init(screen: NSScreen) {
            let granularity = screen.displayUpdateGranularity
            self.init(
                maximumFramesPerSecond: screen.maximumFramesPerSecond, maximumRefreshInterval: Duration.refreshInterval(seconds: screen.maximumRefreshInterval),
                displayUpdateGranularity: granularity == 0 ? .zero : Duration.refreshInterval(seconds: granularity), colorSpace: screen.colorSpace?.cgColorSpace,
                supportsDisplayP3: screen.canRepresent(.p3), supportsSRGB: screen.canRepresent(.sRGB), currentHeadroom: screen.maximumExtendedDynamicRangeColorComponentValue,
                potentialHeadroom: screen.maximumPotentialExtendedDynamicRangeColorComponentValue, referenceHeadroom: screen.maximumReferenceExtendedDynamicRangeColorComponentValue,
                supportsMultiTouch: screen.touchCapabilities.contains(.multiTouch))
        }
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
        case stereo(ID, enabled: Bool, forceBlueLine: Bool)
    }

    @MemberwiseInit(.public) public struct Fade: Hashable, Sendable {
        public let fadeOut: Duration
        public let fadeIn: Duration
        @Init(default: SIMD3<Float>.zero) public let color: SIMD3<Float>

        public static func perform(duration: Duration, from start: Float, to end: Float, color: SIMD3<Float>, synchronous: Bool = true) throws(DesktopError) {
            let interval = Float(duration / .seconds(1))
            var token = CGDisplayFadeReservationToken()
            try unsafe CGAcquireDisplayFadeReservation(interval, &token).checked(.acquireFade)
            let status = CGDisplayFade(token, interval, start, end, color.x, color.y, color.z, synchronous ? 1 : 0)
            let release = CGReleaseDisplayFadeReservation(token)
            try status.checked(.displayFade)
            try release.checked(.releaseFade)
        }

        fileprivate func configure(in transaction: CGDisplayConfigRef) throws(DesktopError) {
            let (outgoing, incoming) = (Float(fadeOut / .seconds(1)), Float(fadeIn / .seconds(1)))
            try unsafe CGConfigureDisplayFadeEffect(transaction, outgoing, incoming, color.x, color.y, color.z).checked(.configureFade)
        }
    }

    public struct Configuration: Codable, Hashable, Identifiable, Sendable {
        private enum CodingKeys: CodingKey {
            case id, registeredUUID, bounds, scale, pixelSize, refreshInterval, diagonalInches, rotation, isMain, isBuiltIn, isAsleep, isOnline, isActive, mirrorSet, model, mode
            case reportedSizeMillimeters, unitNumber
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
        public let mirrorSet: MirrorSet?
        public let unitNumber: UInt32?
        public let model: Model?
        public let mode: Mode?
        public let reportedSizeMillimeters: CGSize?
        public let isActive: Bool
        private var attachment: UUID? = nil

        public init(
            id: ID, bounds: CGRect, uuid: UUID? = nil, scale: Double = 1, pixelSize: CGSize? = nil, refreshInterval: Duration? = nil, diagonalInches: Double? = nil, rotation: Double = 0,
            isMain: Bool = false, isBuiltIn: Bool = false, isAsleep: Bool = false, isOnline: Bool = true, model: Model? = nil, mode: Mode? = nil, reportedSizeMillimeters: CGSize? = nil,
            isActive: Bool = true, unitNumber: UInt32? = nil, mirrorSet: MirrorSet? = nil
        ) {
            let reported = reportedSizeMillimeters?.isPositiveFinite == true ? reportedSizeMillimeters : nil
            let measured = reported.map { size in Measurement(value: hypot(size.width, size.height), unit: UnitLength.millimeters).converted(to: .inches).value }
            (self.id, registeredUUID, self.bounds, self.rotation, self.unitNumber, self.model, self.mode) = (id, uuid, bounds, rotation, unitNumber, model, mode)
            self.mirrorSet = mirrorSet
            self.scale = mode?.scale ?? scale
            self.pixelSize = mode?.pixelSize ?? pixelSize ?? CGSize(width: bounds.width * scale, height: bounds.height * scale)
            self.refreshInterval = mode.map(\.refreshInterval) ?? refreshInterval
            (self.reportedSizeMillimeters, self.diagonalInches) = (reported, diagonalInches ?? measured ?? 0)
            (self.isMain, self.isBuiltIn, self.isAsleep, self.isOnline, self.isActive) = (isMain, isBuiltIn, isAsleep, isOnline, isActive)
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                id: fields.decode(forKey: .id), bounds: fields.decode(forKey: .bounds), uuid: fields.decode(forKey: .registeredUUID), scale: fields.decode(forKey: .scale),
                pixelSize: fields.decode(CGSize.self, forKey: .pixelSize), refreshInterval: fields.decode(forKey: .refreshInterval),
                diagonalInches: fields.decode(Double.self, forKey: .diagonalInches), rotation: fields.decode(forKey: .rotation), isMain: fields.decode(forKey: .isMain),
                isBuiltIn: fields.decode(forKey: .isBuiltIn), isAsleep: fields.decode(forKey: .isAsleep), isOnline: fields.decode(forKey: .isOnline), model: fields.decode(forKey: .model),
                mode: fields.decode(forKey: .mode), reportedSizeMillimeters: fields.decode(forKey: .reportedSizeMillimeters), isActive: fields.decode(forKey: .isActive),
                unitNumber: fields.decode(forKey: .unitNumber), mirrorSet: fields.decode(forKey: .mirrorSet))
        }

        public init(reading id: ID) {
            self = DisplayObservation.system.sampling(id) { attachment in Self(measuring: id, attachment: attachment) } ?? Self(id: id, bounds: .zero, isOnline: false, isActive: false)
        }

        fileprivate init(measuring id: ID, attachment: UUID?) {
            let (raw, bounds, mode) = (id.rawValue, id.bounds, id.mode)
            let pixels = mode?.pixelSize ?? id.pixelSize
            self.init(
                id: id, bounds: bounds, uuid: id.registration, scale: pixels.scaleFactors(across: bounds.size).width, pixelSize: pixels, rotation: CGDisplayRotation(raw),
                isMain: CGDisplayIsMain(raw) != 0, isBuiltIn: CGDisplayIsBuiltin(raw) != 0, isAsleep: id.isAsleep, isOnline: CGDisplayIsOnline(raw) != 0, model: id.model, mode: mode,
                reportedSizeMillimeters: CGDisplayScreenSize(raw), isActive: CGDisplayIsActive(raw) != 0, unitNumber: CGDisplayUnitNumber(raw), mirrorSet: id.mirrorSet)
            self.attachment = attachment
        }

        public var uuid: UUID { registeredUUID ?? attachment ?? id.unregisteredUUID }
        public var isUsable: Bool { isActive && isOnline && !isAsleep && bounds.isFiniteNonEmpty }
        public var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }

        public var scaleFactors: CGSize { (mode == nil ? pixelSize : oriented(pixelSize)).scaleFactors(across: bounds.size) }

        private func oriented(_ size: CGSize) -> CGSize { abs(rotation.truncatingRemainder(dividingBy: 180)) == 90 ? CGSize(width: size.height, height: size.width) : size }

        public var pointsPerMillimeter: CGSize? {
            reportedSizeMillimeters.flatMap { size in
                let physical = oriented(size)
                let density = CGSize(width: bounds.width / physical.width, height: bounds.height / physical.height)
                return rotation.isFinite && bounds.isFiniteNonEmpty && density.isPositiveFinite ? density : nil
            }
        }

        public var hasAttachment: Bool { attachment != nil }
        public var isRetired: Bool { attachment != nil && !isCurrentAttachment }
        public var canPresent: Bool { isUsable && !isRetired }
        public var isCurrentAttachment: Bool { attachment.map { attachment in DisplayObservation.system.isAttached(attachment, to: id) } ?? false }
    }

    public let configuration: Configuration
    public let usableBounds: CGRect
    @Init(default: nil) public let name: String?
    @Init(default: PaddingInsets.zero) public let safeAreaInsets: PaddingInsets
    @Init(default: nil) public let notch: CGRect?
    @Init(default: nil) public let auxiliaryTopLeftArea: CGRect?
    @Init(default: nil) public let auxiliaryTopRightArea: CGRect?
    @Init(default: BezelRadii.zero) public let bezelRadii: BezelRadii
    @Init(default: nil) public let stageManagerEdge: Direction?
    @Init(.public) public package(set) var stageManagerExtent: Double? = nil
    @Init(default: SystemTiling()) public let systemTiling: SystemTiling
    @Init(default: nil) public let appKitFrame: CGRect?
    @Init(default: nil) public let backingScaleFactor: CGFloat?
    @Init(default: nil) public let minimumRefreshInterval: Duration?
    @Init(default: nil) public let capabilities: Capabilities?
    @Init(default: nil) public let visibleInsets: PaddingInsets?

    public init(unobstructed configuration: Configuration) { self.init(configuration: configuration, usableBounds: configuration.bounds) }

    public var id: Configuration.ID { configuration.id }
    public var refreshInterval: Duration? { minimumRefreshInterval ?? configuration.refreshInterval }
    public var visibleBounds: CGRect { visibleInsets?.insetting(configuration.bounds) ?? usableBounds }

    public var effectiveScale: Double { backingScaleFactor?.positiveFinite.map(Double.init) ?? configuration.scale.positiveFinite ?? 1 }

    public var refreshIntervals: ClosedRange<Duration>? {
        minimumRefreshInterval.flatMap { minimum in (capabilities?.maximumRefreshInterval).flatMap { maximum in minimum > .zero && minimum <= maximum ? minimum...maximum : nil } }
    }

    public var quartzToAppKit: CGAffineTransform? {
        appKitFrame.flatMap { frame in
            let bounds = configuration.bounds
            return frame.isFiniteNonEmpty && bounds.isFiniteNonEmpty && frame.size == bounds.size
                ? CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: frame.minX - bounds.minX, ty: frame.maxY + bounds.minY) : nil
        }
    }

    public subscript<Value>(dynamicMember path: KeyPath<Configuration, Value>) -> Value { configuration[keyPath: path] }

    public func placement(of frame: CGRect) -> (appKit: CGRect, quartz: CGRect)? {
        quartzToAppKit.flatMap { transform in
            let aligned = configuration.canPresent && frame.isFiniteNonEmpty ? frame.applying(transform).pixelAligned(scale: effectiveScale) : .null
            return aligned.isFiniteNonEmpty ? (aligned, aligned.applying(transform.inverted())) : nil
        }
    }

    // --- [READING]

    public static func ids(_ scope: Scope = .active, retries: Int = 1) throws(DesktopError) -> [ID] {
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
                try unsafe query(0, nil, &count).checked(call)
                let capacity = UInt32(clamping: Int(count) + 1)
                let ids = try unsafe [CGDirectDisplayID](unsafeUninitializedCapacity: Int(capacity)) { buffer, written throws(DesktopError) in
                    var matched: UInt32 = 0
                    try unsafe query(capacity, buffer.baseAddress, &matched).checked(call)
                    written = Int(min(capacity, matched))
                    try DesktopError.require(matched <= count, .size(call, expected: Int(count), read: Int(matched)))
                }
                return ids.map(ID.init(rawValue:))
            }
            return switch reading {
            case .failure(.size) where attempt < retries: nil
            default: reading
            }
        }?.get() ?? []
    }

    // --- [CONFIGURATION]

    public static func restorePermanentConfiguration() { CGRestorePermanentDisplayConfiguration() }

    public static func apply(_ changes: [Change], lasting scope: CGConfigureOption = .forAppOnly, fade: Fade? = nil) throws(DesktopError) {
        let displays = changes.lazy.compactMap { change in change[case: \.mode]?.on }.uniqued()
        let modes = try Dictionary(uniqueKeysWithValues: displays.map { id throws(DesktopError) in (id, try id.supportedModes(includingDuplicates: true)) })
        try unsafe apply(
            changes,
            begin: { () throws(DesktopError) in
                var opened: CGDisplayConfigRef?
                try unsafe CGBeginDisplayConfiguration(&opened).checked(.beginConfiguration)
                return try unsafe DesktopError.require(opened, or: .graphics(.beginConfiguration, GraphicsStatus(.invalidContext)))
            }, prepare: { transaction throws(DesktopError) in try unsafe fade?.configure(in: transaction) },
            stage: { change, transaction throws(DesktopError) in try unsafe change.configure(in: transaction, modes: modes) },
            cancel: { transaction in unsafe CGCancelDisplayConfiguration(transaction) }, complete: { transaction in unsafe CGCompleteDisplayConfiguration(transaction, scope) })
    }

    static func apply<Transaction>(
        _ changes: [Change], begin: () throws(DesktopError) -> Transaction, prepare: (Transaction) throws(DesktopError) -> Void = { _ in }, stage: (Change, Transaction) throws(DesktopError) -> Void,
        cancel: (Transaction) -> CGError, complete: (Transaction) -> CGError
    ) throws(DesktopError) {
        switch changes.count {
        case 0: return
        default:
            let transaction = try begin()
            do throws(DesktopError) {
                try prepare(transaction)
                try changes.forEach { change throws(DesktopError) in try stage(change, transaction) }
            } catch {
                let status = cancel(transaction)
                throw status == .success ? error : .cancellationFailed(error, GraphicsStatus(status))
            }
            try complete(transaction).checked(.completeConfiguration)
        }
    }
}

extension Display.Mode {
    public init(_ mode: CGDisplayMode) { self.init(mode, flags: Flags(rawValue: mode.ioFlags)) }

    private init(_ mode: CGDisplayMode, flags: Flags?) {
        self.init(
            id: mode.ioDisplayModeID, size: CGSize(width: mode.width, height: mode.height), pixelSize: CGSize(width: mode.pixelWidth, height: mode.pixelHeight),
            refreshInterval: Duration.refreshInterval(seconds: 1 / mode.refreshRate), isUsableForDesktop: mode.isUsableForDesktopGUI(), flags: flags)
    }

    fileprivate func matches(_ mode: CGDisplayMode) -> Bool { id == mode.ioDisplayModeID && self == Self(mode, flags: flags.map { _ in Flags(rawValue: mode.ioFlags) }) }
}

extension Display.Change {
    fileprivate func configure(in transaction: CGDisplayConfigRef, modes: [Display.ID: [CGDisplayMode]]) throws(DesktopError) {
        switch self {
        case .mode(let mode, let id):
            let supported = try DesktopError.require(modes[id]?.first(where: mode.matches), or: .unsupported(mode, on: id))
            try unsafe CGConfigureDisplayWithDisplayMode(transaction, id.rawValue, supported, nil).checked(.configureMode)
        case .origin(let point, let id):
            func coordinate(_ value: CGFloat) throws(DesktopError) -> Int32 { try DesktopError.require(Int32(exactly: value.rounded()), or: .graphics(.configureOrigin, GraphicsStatus(.rangeCheck))) }
            try unsafe CGConfigureDisplayOrigin(transaction, id.rawValue, coordinate(point.x), coordinate(point.y)).checked(.configureOrigin)
        case .stereo(let id, let enabled, let forceBlueLine): try unsafe CGConfigureDisplayStereoOperation(transaction, id.rawValue, enabled ? 1 : 0, forceBlueLine ? 1 : 0).checked(.configureStereo)
        case .mirror(let id, let source): try unsafe CGConfigureDisplayMirrorOfDisplay(transaction, id.rawValue, source?.rawValue ?? kCGNullDirectDisplay).checked(.configureMirror)
        }
    }
}

extension Display.Configuration {
    func display(
        named name: String? = nil, frame: CGRect, visibleFrame: CGRect, safeAreaInsets safe: PaddingInsets = .zero, besideNotch areas: (left: CGRect, right: CGRect)? = nil,
        bezelRadii: BezelRadii = .zero, stageManagerEdge: Direction? = nil, systemTiling: Display.SystemTiling = [], backingScaleFactor: CGFloat? = nil, minimumRefreshInterval: Duration? = nil,
        capabilities: Display.Capabilities? = nil
    ) -> Display? {
        let margins = PaddingInsets(
            top: max(0, frame.maxY - visibleFrame.maxY), bottom: max(0, visibleFrame.minY - frame.minY), left: max(0, visibleFrame.minX - frame.minX), right: max(0, frame.maxX - visibleFrame.maxX))
        let usable = PaddingInsets(top: max(safe.top, margins.top), bottom: max(safe.bottom, margins.bottom), left: max(safe.left, margins.left), right: max(safe.right, margins.right)).insetting(
            bounds)
        let notch = areas.flatMap { left, right -> CGRect? in
            let aligned =
                frame.size == bounds.size && safe.top > 0 && left.isFiniteNonEmpty && right.isFiniteNonEmpty && frame.contains(left) && frame.contains(right) && left.minX == frame.minX
                && right.maxX == frame.maxX && left.maxY == frame.maxY && right.maxY == frame.maxY
            return aligned && right.minX > left.maxX ? CGRect(x: bounds.minX + (left.maxX - frame.minX), y: bounds.minY, width: right.minX - left.maxX, height: safe.top) : nil
        }
        return bounds.isFiniteNonEmpty && frame.isFiniteNonEmpty && visibleFrame.isFiniteNonEmpty && usable.isFiniteNonEmpty
            ? Display(
                configuration: self, usableBounds: usable, name: name, safeAreaInsets: safe, notch: notch,
                auxiliaryTopLeftArea: areas?.left.flipped(in: frame).offsetBy(dx: bounds.minX, dy: bounds.minY),
                auxiliaryTopRightArea: areas?.right.flipped(in: frame).offsetBy(dx: bounds.minX, dy: bounds.minY), bezelRadii: bezelRadii, stageManagerEdge: stageManagerEdge,
                systemTiling: systemTiling, appKitFrame: frame, backingScaleFactor: backingScaleFactor, minimumRefreshInterval: minimumRefreshInterval, capabilities: capabilities,
                visibleInsets: margins) : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Tagged<Display, CGDirectDisplayID> {
    public init?(uuid: UUID) {
        switch uuid.cfUUID.map({ identifier in Self(rawValue: CGDisplayGetDisplayIDFromUUID(identifier)) }) {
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
    public var scale: Double { mode?.scale ?? pixelSize.scaleFactors(across: bounds.size).width }

    public func modes(includingDuplicates: Bool = true) throws(DesktopError) -> [Display.Mode] { try supportedModes(includingDuplicates: includingDuplicates).map(Display.Mode.init) }

    @MainActor public var screen: NSScreen? { NSScreen.screens.first { screen in screen.displayID == self } }
    @MainActor public var refreshInterval: Duration? { screen.flatMap { Duration.refreshInterval(seconds: $0.minimumRefreshInterval) } ?? mode?.refreshInterval }

    fileprivate var model: Display.Model? {
        let (vendor, product, serial) = (CGDisplayVendorNumber(rawValue), CGDisplayModelNumber(rawValue), CGDisplaySerialNumber(rawValue))
        return vendor == .max || vendor == UInt32(kDisplayVendorIDUnknown) || product == .max
            ? nil : Display.Model(vendor: vendor, product: product, serialNumber: serial == 0 || serial == .max ? nil : serial)
    }

    fileprivate var mirrorSet: Display.MirrorSet? {
        let source = CGDisplayMirrorsDisplay(rawValue)
        return source != kCGNullDirectDisplay || CGDisplayIsInMirrorSet(rawValue) != 0
            ? Display.MirrorSet(
                primaryID: source == kCGNullDirectDisplay ? self : Self(rawValue: source), isHardware: CGDisplayIsInHWMirrorSet(rawValue) != 0, isPermanent: CGDisplayIsAlwaysInMirrorSet(rawValue) != 0
            ) : nil
    }

    fileprivate var registration: UUID? { unsafe CGDisplayCreateUUIDFromDisplayID(rawValue).map { registered in UUID(unsafe registered.takeRetainedValue()) } }
    fileprivate var pixelSize: CGSize { CGSize(width: CGDisplayPixelsWide(rawValue), height: CGDisplayPixelsHigh(rawValue)) }

    fileprivate func supportedModes(includingDuplicates: Bool) throws(DesktopError) -> [CGDisplayMode] {
        let options = includingDuplicates ? [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary : nil
        let catalog = try DesktopError.require(CGDisplayCopyAllDisplayModes(rawValue, options), or: .invalidDisplay(self))
        return try DesktopError.require(catalog as? [CGDisplayMode], or: .graphics(.displayModes, GraphicsStatus(.typeCheck)))
    }

    fileprivate var unregisteredUUID: UUID { UUID(high: 0, low: UInt64(rawValue)) }
}

extension Duration { fileprivate static func refreshInterval(seconds: Double) -> Self? { seconds > 0 && seconds < Double(Int64.max) ? .seconds(seconds) : nil } }

extension CGSize {
    fileprivate func scaleFactors(across points: CGSize) -> CGSize { CGSize(width: (width / points.width).positiveFinite ?? 1, height: (height / points.height).positiveFinite ?? 1) }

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
                    stageManagerEdge: preferences.stageManagerEdge, systemTiling: preferences.systemTiling, backingScaleFactor: backingScaleFactor.positiveFinite,
                    minimumRefreshInterval: Duration.refreshInterval(seconds: minimumRefreshInterval), capabilities: .init(screen: self))
            }
        }
    }
}
