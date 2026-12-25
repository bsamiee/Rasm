internal import CasePathsCore
public import Color
public import Desktop
internal import Encoding
internal import Files
internal import Foundation
public import Keyboard
public import System
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowSettings: Codable, Equatable, Sendable {
    public struct Input: Codable, Equatable, Sendable {
        public var eventTap = EventTapPolicy.default
        public var multitouch = MultitouchPolicy.default
        public var windows = WindowFilterPolicy(excludedTags: [], minimumAlpha: .zero)
        public var hyperKey: HyperKeyPolicy?
        public var symbolicHotKeys: Set<UInt32> = []
        public var reservedShortcutCacheTTL: Duration = .seconds(30)

        public init() {}
    }

    public struct Overlays: Codable, Equatable, Sendable {
        public var radial = RadialMenuConfiguration()
        public var zones = ZonePreviewConfiguration()
        public var focusBorder = FocusBorderConfiguration()
        public var navigation = WorkspaceNavigationConfiguration()
        public var switcher = SwitcherConfiguration()
        public var proxy = WindowProxyStyle()
        public var glassVariant: Int?
        public var forcesActiveAppearance: Bool?
        public var proxyPixelBudget: Int?
        public var lockScreenLevel: Int32?
        public var accent = WindowAccent.system
        public var avoidsOccupiedMenuBar = true
        public var notchToasts = false

        public init() {}
    }

    public struct Socket: Codable, Equatable, Sendable {
        public var enabled = true
        public var requestTimeout: Duration?
        public var maxConcurrentCalls: Int?
        public var maxLineBytes = Int.max
        public var allowedUID: UInt32?

        public init() {}

        public var allowedUser: UserID? {
            get { allowedUID.map(UserID.init(rawValue:)) }
            set { allowedUID = newValue?.rawValue }
        }
    }

    public static let `default` = Self()

    public var policy: DesktopPolicy
    public var bindings = BindingStore<KeyChord>()
    public var rules = RuleMatcher()
    public var zones = ZoneStore()
    public var input = Input()
    public var overlays = Overlays()
    public var motion = WindowMotion.instant
    public var socket = Socket()

    public init(policy: DesktopPolicy = .standard, shortcuts: [KeyChord: WindowCommand] = [:]) {
        self.policy = policy
        self.shortcuts = shortcuts
    }

    public var shortcuts: [KeyChord: WindowCommand] {
        get { Dictionary(uniqueKeysWithValues: bindings.bindings.map { link in (link.trigger, link.command) }) }
        set {
            bindings = BindingStore(
                bindings: newValue.sorted { lhs, rhs in lhs.key.description < rhs.key.description }.map { key, command in
                    let present = bindings.link(for: key)
                    return BindingLink(
                        trigger: key, command: command, id: present?.id ?? UUID(), sequenceOriginID: present?.sequenceOriginID, allowsReservedShortcut: present?.allowsReservedShortcut ?? false)
                })
        }
    }

    mutating func clamp() {
        policy.clamp()
        input.eventTap.clamp()
        input.multitouch.clamp()
        input.reservedShortcutCacheTTL = max(.zero, input.reservedShortcutCacheTTL)
        overlays.radial = overlays.radial.clamped
        overlays.focusBorder.clamp()
        overlays.navigation = overlays.navigation.clamped
        overlays.zones.clamp()
        overlays.switcher.clamp()
        overlays.proxy.clamp()
        socket.requestTimeout = socket.requestTimeout.map { duration in max(.zero, duration) }
        socket.maxConcurrentCalls = socket.maxConcurrentCalls.map { count in max(1, count) }
        socket.maxLineBytes = max(1, socket.maxLineBytes)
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

    case instant
    case frame(duration: Duration, interval: Duration)
    case proxy(duration: Duration, interval: Duration, mode: WindowProxyMode = .card, rendering: ProxyRendering = .combined)
}

struct WindowSettingsFile: Sendable {
    let path: FilePath
    let defaults: WindowSettings

    func load() throws(WindowControlError) -> WindowSettings? {
        try storing {
            let url = path.url
            return try url.ifPresent {
                let decoder = JSONDecoder()
                decoder.allowsJSON5 = true
                return try settings(changedBy: decoder.decode(JSONValue.self, from: Data(contentsOf: url)))
            }
        }
    }

    func save(_ settings: WindowSettings) throws(WindowControlError) {
        try storing {
            let changes = try value(of: defaults).patch(to: value(of: settings)).flatMap { patch in meaningful(patch, within: \.self) }
            try path.url.writeAtomically(JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encodeLine(changes ?? .object([:])))
        }
    }

    private func meaningful(_ patch: JSONValue, within wrap: @escaping (JSONValue) -> JSONValue) -> JSONValue? {
        switch patch {
        case .object(let fields):
            let kept = fields.compactMapKeyedValues { key, value in meaningful(value) { inner in wrap(.object([key: inner])) } }
            return kept.isEmpty ? nil : .object(kept)
        default: return Result { try settings(changedBy: wrap(patch)) }[case: \.success] == defaults ? nil : patch
        }
    }

    private func settings(changedBy changes: JSONValue) throws(any Error) -> WindowSettings {
        try JSONDecoder().decode(WindowSettings.self, from: JSONEncoder().encode(value(of: defaults).applying(changes)))
    }

    private func value(of settings: WindowSettings) throws(any Error) -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(settings)) }

    private func storing<Value>(_ body: () throws(any Error) -> Value) throws(WindowControlError) -> Value {
        try WindowControlError.catching(body()) { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }
    }
}
