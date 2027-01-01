internal import Algorithms
internal import AppKit
public import Color
public import Containers
public import CoreHID
public import Desktop
public import Encoding
internal import Foundation
public import JSONRPC
public import Keyboard
internal import MemberwiseInit
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowSettings: Codable, Editable, Equatable, Sendable {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Input: Codable, Equatable, Sendable {
        public var eventTap: EventTapPolicy = .default
        public var deviceRefresh: DeviceRefreshPolicy = .init()
        public var multitouch: MultitouchPolicy = .default
        public var windows: WindowFilterPolicy = .init(excludedTags: [], minimumAlpha: .zero)
        public var hyperKey: HyperKeyPolicy?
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
        public var radial: RadialMenuConfiguration = .init()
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
        public var notchToasts = false

        fileprivate mutating func clamp() {
            (radial, navigation) = (radial.clamped, navigation.clamped)
            focusBorder.clamp()
            zones.clamp()
            switcher.clamp()
            proxy.clamp()
            proxyPixelBudget = proxyPixelBudget.map { max(0, $0) }
            glassVariant = glassVariant.flatMap { variant in NSGlassEffectView.variantRange.contains(variant) ? variant : nil }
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

    public init(policy: DesktopPolicy = .standard, shortcuts: [KeyChord: WindowCommand]) {
        self.init(policy: policy)
        self.shortcuts = shortcuts
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            policy: fields.decode(forKey: .policy), bindings: fields.decode(forKey: .bindings), rules: fields.decode(forKey: .rules), zones: fields.decode(forKey: .zones),
            input: fields.decode(forKey: .input), overlays: fields.decode(forKey: .overlays), motion: fields.decode(forKey: .motion), socket: fields.decode(forKey: .socket))
    }

    public var shortcuts: [KeyChord: WindowCommand] {
        get { Dictionary(uniqueKeysWithValues: bindings.bindings.lazy.map { link in (link.trigger, link.command) }) }
        set {
            let existing = bindings.bindings.keyed(by: \.trigger)
            bindings = BindingStore(
                bindings: newValue.sorted { lhs, rhs in lhs.key.description < rhs.key.description }.map { key, command in
                    existing[key]?.assigning(command, to: key) ?? BindingLink(trigger: key, command: command)
                })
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
        policy = retained
        return self
    }
}

@MemberwiseInit(.public) public struct HyperKeyPolicy: Codable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case source
        case destination
    }

    public static let `default` = Self()

    public var source: HIDUsage = .keyboardOrKeypad(.keyboardCapsLock)
    public var destination: HIDUsage = .keyboardOrKeypad(.keyboardF18)

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let usage = { (key: CodingKeys) throws(any Error) in
            let value = try fields.decode(UInt64.self, forKey: key)
            return try DecodingError.require(HIDUsage(mapping: value), or: .dataCorruptedError(forKey: key, in: fields, debugDescription: "Expected a HID usage page and usage"))
        }
        (source, destination) = try (usage(.source), usage(.destination))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(source.mapping, forKey: .source)
        try fields.encode(destination.mapping, forKey: .destination)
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

    @MemberwiseInit(.public) public struct Timing: Codable, Equatable, Sendable {
        @Init @Seconds public var duration: Duration = .milliseconds(180)
        @Init @Seconds public var interval: Duration? = nil
    }

    case instant
    case frame(timing: Timing = Timing())
    case proxy(timing: Timing = Timing(), mode: WindowProxyMode = .card, rendering: ProxyRendering = .combined)

    fileprivate var clamped: Self {
        func bounded(_ timing: Timing) -> Timing { Timing(duration: max(.zero, timing.duration), interval: timing.interval.map { max(.zero, $0) }) }
        return switch self {
        case .instant: self
        case .frame(let timing): .frame(timing: bounded(timing))
        case .proxy(let timing, let mode, let rendering): .proxy(timing: bounded(timing), mode: mode, rendering: rendering)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BinaryFloatingPoint {
    func clamped(to limits: ClosedRange<Self> = 0...Self.greatestFiniteMagnitude, fallback: @autoclosure () -> Self) -> Self {
        min(limits.upperBound, max(limits.lowerBound, isFinite ? self : fallback()))
    }
}

extension WindowCommand {
    fileprivate func excludingDisplays(_ ids: Set<UUID>) -> Self? {
        switch self {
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
        case .paired(let primary, let opposite): primary.excludingDisplays(ids).flatMap { first in opposite.excludingDisplays(ids).map { second in .paired(primary: first, opposite: second) } }
        default: self
        }
    }
}
