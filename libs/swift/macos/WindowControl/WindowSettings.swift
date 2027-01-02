internal import Algorithms
internal import CasePathsCore
public import Color
public import Containers
public import CoreGraphics
public import Desktop
public import Effects
public import Encoding
internal import Files
internal import Foundation
public import HIDDevices
public import Interface
public import JSONRPC
public import Keyboard
internal import MemberwiseInit
public import OrderedCollections
internal import System
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowSettings: Codable, Editable, Equatable, Sendable {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Input: Codable, Equatable, Sendable {
        public var eventTap: EventTapPolicy = .default
        public var deviceRefresh: DeviceRefreshPolicy = .init()
        public var multitouch: MultitouchPolicy = .default
        public var windows: WindowFilterPolicy = .init(minSize: CGSize(width: 48, height: 48), excludedTags: [])
        public var userKeyMapping: UserKeyMappings.Policy?
        public var eventBufferCapacity = 256
        @Init @Seconds public var reservedShortcutCacheTTL: Duration = .seconds(30)
        @Init @Seconds public var windowNotificationRetryInterval: Duration = .milliseconds(100)

        fileprivate mutating func clamp() {
            eventTap.clamp()
            multitouch.clamp()
            deviceRefresh.delay = max(.zero, deviceRefresh.delay)
            deviceRefresh.retries = deviceRefresh.retries.map { delay in max(.zero, delay) }
            eventBufferCapacity = max(1, eventBufferCapacity)
            reservedShortcutCacheTTL = max(.zero, reservedShortcutCacheTTL)
            windowNotificationRetryInterval = windowNotificationRetryInterval > .zero ? windowNotificationRetryInterval : Self().windowNotificationRetryInterval
        }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Overlays: Codable, Equatable, Sendable {
        public var radial: RadialMenuConfiguration<Int, OverlayLighting> = .init()
        public var zones: ZonePreviewConfiguration = .init()
        public var focusBorder: FocusBorderConfiguration = .init()
        public var navigation: WorkspaceNavigationConfiguration = .init()
        public var switcher: SwitcherConfiguration = .init()
        public var proxy: WindowProxyStyle = .init()
        public var glassVariant: Int?
        public var forcesActiveAppearance = false
        public var proxyPixelBudget: Int?
        public var lockScreenLevel: Int32?
        public var accent: WindowAccent = .system
        public var avoidsOccupiedMenuBar = true
        public var showsNoticesInNotch = false
        public var noticeAlignment: CGPoint?

        fileprivate mutating func clamp() {
            radial.style = radial.style?.clamped
            navigation = navigation.clamped
            focusBorder.clamp()
            zones.clamp()
            switcher.clamp()
            proxy.clamp()
            proxyPixelBudget = proxyPixelBudget.map { max(0, $0) }
            noticeAlignment = noticeAlignment.flatMap { point in point.isFinite ? point.clamped(to: CGRect(x: 0, y: 0, width: 1, height: 1)) : nil }
        }
    }

    @MemberwiseInit(.public) public struct Socket: Codable, Equatable, Sendable {
        public var enabled = true
        @Init @Seconds public var requestTimeout: Duration? = nil
        public var server: JSONRPC::Server.Configuration = .init()

        fileprivate mutating func clamp() { requestTimeout = requestTimeout.map { duration in max(.zero, duration) } }
    }

    public static let `default` = Self()

    public var policy: DesktopPolicy { didSet { policy.clamp() } }
    public var bindings: BindingStore<KeyChord>
    public var rules: RuleMatcher
    public var zones: ZoneStore
    public var input: Input { didSet { input.clamp() } }
    public var overlays: Overlays { didSet { overlays.clamp() } }
    public var motion: WindowMotion { didSet { motion = motion.clamped } }
    public var socket: Socket { didSet { socket.clamp() } }

    public init(
        policy: DesktopPolicy = .standard, bindings: BindingStore<KeyChord> = .init(), rules: RuleMatcher = .init(), zones: ZoneStore = .init(), input: Input = .init(), overlays: Overlays = .init(),
        motion: WindowMotion = .instant, socket: Socket = .init()
    ) {
        (self.policy, self.bindings, self.rules, self.zones) = (policy, bindings, rules, zones)
        (self.input, self.overlays, self.motion, self.socket) = (input, overlays, motion.clamped, socket)
        self.policy.clamp()
        self.input.clamp()
        self.overlays.clamp()
        self.socket.clamp()
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            policy: fields.decode(forKey: .policy), bindings: fields.decode(forKey: .bindings), rules: fields.decode(forKey: .rules), zones: fields.decode(forKey: .zones),
            input: fields.decode(forKey: .input), overlays: fields.decode(forKey: .overlays), motion: fields.decode(forKey: .motion), socket: fields.decode(forKey: .socket))
    }

    public var shortcuts: OrderedDictionary<KeyChord, WindowCommand> {
        get { OrderedDictionary(uniqueKeysWithValues: bindings.bindings.lazy.map { link in (link.trigger, link.command) }) }
        set {
            let existing = bindings.bindings.keyed(by: \.trigger)
            bindings = BindingStore(bindings: newValue.map { key, command in existing[key]?.assigning(command, to: key) ?? BindingLink(trigger: key, command: command) })
        }
    }

    consuming func excludingDisplays(_ ids: Set<UUID>) -> Self {
        zones = zones.excludingDisplays(ids)
        bindings = BindingStore(bindings: bindings.bindings.compactMap { link in link.command.excludingDisplays(ids).map { link.assigning($0, to: link.trigger) } })
        rules.rules = rules.rules.map { rule in rule.with { $0.outcome.command = rule.outcome.command?.excludingDisplays(ids) } }
        var retained = policy
        retained.radialCenterCommand = policy.radialCenterCommand?.excludingDisplays(ids)
        retained.radialSlotCommands = policy.radialSlotCommands.compactMapValues { $0.excludingDisplays(ids) }
        retained.gestureBindings = policy.gestureBindings.compactMapValues { action in
            switch action {
            case .execute(let command): command.excludingDisplays(ids).map(GestureBinding.Action.execute)
            case .stripViewport(let fallback): .stripViewport(fallback: fallback?.excludingDisplays(ids))
            }
        }
        retained.displayLayoutModes = policy.displayLayoutModes.filter { display, _ in !ids.contains(display) }
        policy = retained
        return self
    }
}

struct WindowSettingsFile: Sendable {
    let path: FilePath
    let defaults: WindowSettings

    private var file: CodableFile<JSONValue> {
        CodableFile(path.url, format: .json(encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]), decoder: JSONDecoder(allowsJSON5: true), endsWithNewline: true))
    }

    func load() throws(WindowControlError) -> (settings: WindowSettings, refused: JSONValue?)? {
        try WindowControlError.persisting(path) { () throws(FileError) in
            try file.read().map { stored throws(FileError) in
                try FileError.catching {
                    let (document, refused) = Self.accept(stored, over: try defaults.document)
                    let settings: WindowSettings = try document.decoded()
                    let unread = Self.unread(stored, in: try settings.document)
                    return (settings, unread.map { unread in refused.map(unread.applying) ?? unread } ?? refused)
                }
            }
        }
    }

    @discardableResult func save(_ settings: WindowSettings, over previous: WindowSettings, excludingDisplays ids: Set<UUID> = []) throws(WindowControlError) -> WindowControlError? {
        try settings == previous
            ? nil
            : WindowControlError.persisting(path) { () throws(FileError) in
                try file.update { stored in
                    let base = try defaults.excludingDisplays(ids).document
                    let edits = try previous.excludingDisplays(ids).document.patch(to: settings.excludingDisplays(ids).document)
                    let held = stored ?? .object([:])
                    try DecodingError.require(
                        edits == nil || held.object != nil, .typeMismatch([String: JSONValue].self, .init(codingPath: [], debugDescription: "The stored settings are not an object")))
                    return (try edits.map { edits in try base.patch(to: base.applying(held).applying(edits)) ?? .object([:]) } ?? held, ())
                }.warning
            }.map { cause in WindowControlError.statePersistenceFailed(path: cause.committedReplacement ?? path, cause: cause) }
    }

    private static func accept(_ patch: JSONValue, at path: [String] = [], over held: JSONValue) -> (document: JSONValue, refused: JSONValue?) {
        func stating(_ value: JSONValue) -> JSONValue { path.reversed().reduce(value) { inner, key in .object([key: inner]) } }
        let fields = patch.object ?? [:]
        let removed = path.reduce(Optional(held)) { value, key in value?[key] }?.object?.filter { key, _ in fields[key] == nil }.mapValues { _ in JSONValue.null }
        let replacement = patch.object.map { fields in JSONValue.object(fields.merging(removed ?? [:]) { stated, _ in stated }) }
        func divided() -> (document: JSONValue, refused: JSONValue?) {
            let parts = path.count < 2 ? fields.sorted { lhs, rhs in lhs.key < rhs.key } : []
            return parts.reduce((document: held, refused: parts.isEmpty ? stating(patch) : nil)) { state, field in
                let (document, refused) = accept(field.value, at: path + [field.key], over: state.document)
                return (document, refused.map { refused in state.refused.map { earlier in earlier.applying(refused) } ?? refused } ?? state.refused)
            }
        }
        let readable = [patch, replacement].lazy.compactMap(\.self).map { value in held.applying(stating(value)) }.first { document in (try? document.decoded(as: WindowSettings.self)) != nil }
        return readable.map { document in (document, nil) } ?? divided()
    }

    private static func unread(_ patch: JSONValue, in document: JSONValue?) -> JSONValue? {
        switch (patch, document) {
        case (.object(let fields), .object(let held)?):
            let missing = fields.compactMapKeyedValues { key, field in unread(field, in: held[key]) }
            return missing.isEmpty ? nil : .object(missing)
        case (.null, .some), (_, .some): return nil
        case (let value, nil): return value == .null ? nil : value
        }
    }
}

public enum WindowAccent: Codable, Equatable, Sendable {
    case system
    case wallpaper
    case fixed(PerceptualColor)
}

public enum WindowMotion: Codable, Equatable, Sendable {
    public enum ProxyRendering: String, Codable, Equatable, Sendable {
        case native
        case shader
        case combined
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Timing: Equatable, Sendable {
        @Init @Seconds public var duration: Duration = .milliseconds(180)
        @Init @Seconds public var interval: Duration? = nil
        public var shape: MotionCurve.Shape = .easeOut

        @MainActor var frames: FrameMotion {
            let curve = MotionCurve(shape: shape, duration: duration)
            return .system(curve.frames(every: interval))
        }
        fileprivate var clamped: Self { Self(duration: max(.zero, duration), interval: interval.map { interval in max(.zero, interval) }, shape: shape) }
    }

    case instant
    case frame(timing: Timing = Timing())
    case proxy(timing: Timing = Timing(), mode: WindowProxyMode = .card, rendering: ProxyRendering = .combined)

    fileprivate var clamped: Self {
        switch self {
        case .instant: self
        case .frame(let timing): .frame(timing: timing.clamped)
        case .proxy(let timing, let mode, let rendering): .proxy(timing: timing.clamped, mode: mode, rendering: rendering)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowSettings { fileprivate var document: JSONValue { get throws(CodingError) { try JSONValue.object([:]).applying(JSONValue(encoding: self)) } } }

extension BinaryFloatingPoint {
    func clamped(to limits: ClosedRange<Self> = 0...Self.greatestFiniteMagnitude, fallback: @autoclosure () -> Self) -> Self {
        min(limits.upperBound, max(limits.lowerBound, isFinite ? self : fallback()))
    }
}

extension WindowCommand {
    fileprivate func excludingDisplays(_ ids: Set<UUID>) -> Self? {
        switch self {
        case .place(.grid(let cell, let displays, let margins, let gaps)): .place(.grid(cell, displays: displays.filter { display, _ in !ids.contains(display) }, margins: margins, gaps: gaps))
        case .zones(.edit(let surface?)) where ids.contains(surface.displayUUID): .zones(.edit())
        case .zones(.assign(_, let surface)) where ids.contains(surface.displayUUID), .zones(.cycleTab(let surface, _, _)) where ids.contains(surface.displayUUID): nil
        case .workspace(.switchTo(let slot, let surface?)) where ids.contains(surface.displayUUID): .workspace(.switchTo(slot: slot))
        case .workspace(.setLayoutMode(.logical(let key), _)) where ids.contains(key.surface.displayUUID), .workspace(.moveWindow(let key)) where ids.contains(key.surface.displayUUID): nil
        case .workspace(.save(let layout)): .workspace(.save(layout: layout.excludingDisplays(ids)))
        case .cycle(let id, let steps, let reverse):
            switch steps.compactMap({ $0.excludingDisplays(ids) }) {
            case [] where !steps.isEmpty: nil
            case let retained: .cycle(id: id, steps: retained, reverseOnShift: reverse)
            }
        case .workspace(.capture(_, _, .display(let uuid))) where ids.contains(uuid), .workspace(.editCapture(_, _, .display(let uuid))) where ids.contains(uuid): nil
        case .paired(let primary, let opposite): primary.excludingDisplays(ids).flatMap { first in opposite.excludingDisplays(ids).map { second in .paired(primary: first, opposite: second) } }
        case .focus, .place, .tile, .strip, .arrange, .switcher, .zones, .workspace, .display, .space, .moveToSpace, .system, .hideAtEdge, .restoreFromEdge: self
        }
    }
}
