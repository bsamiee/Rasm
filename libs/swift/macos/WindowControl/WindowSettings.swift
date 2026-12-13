public import Color
public import Desktop
internal import Encoding
internal import Files
internal import Foundation
public import Keyboard
public import System
public import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowSettings: Codable, Equatable, Sendable {
    // --- [SETTINGS]

    public static let `default` = Self()

    public var policy: DesktopPolicy
    public var bindings = BindingStore<KeyChord>()
    public var rules = RuleMatcher()
    public var zones = ZoneStore()
    public var input = Input()
    public var overlays = Overlays()
    public var motion = WindowMotion.instant
    public var socket = Socket()

    fileprivate enum CodingKeys: String, CodingKey {
        case policy
        case bindings
        case rules
        case zones
        case input
        case overlays
        case motion
        case socket
    }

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

    // --- [INVARIANTS]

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

    // --- [INPUT]

    public struct Input: Codable, Equatable, Sendable {
        public var eventTap = EventTapPolicy.default
        public var multitouch = MultitouchPolicy.default
        public var windows = WindowFilterPolicy(excludedTags: [], minimumAlpha: .zero)
        public var hyperKey: HyperKeyPolicy?
        public var symbolicHotKeys: Set<UInt32> = []
        public var reservedShortcutCacheTTL: Duration = .seconds(30)

        public init() {}
    }

    // --- [OVERLAYS]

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

    // --- [SOCKET]

    public struct Socket: Codable, Equatable, Sendable {
        public var enabled = true
        public var requestTimeout: Duration?
        public var maxConcurrentCalls: Int?
        public var maxLineBytes = Int.max
        public var allowedUID: UInt32?

        public var allowedUser: UserID? {
            get { allowedUID.map(UserID.init(rawValue:)) }
            set { allowedUID = newValue?.rawValue }
        }

        public init() {}
    }
}

public enum WindowAccent: Codable, Equatable, Sendable {
    case system
    case wallpaper
    case fixed(PerceptualColor)
}

public enum WindowMotion: Codable, Equatable, Sendable {
    case instant
    case frame(duration: Duration, interval: Duration)
    case proxy(duration: Duration, interval: Duration, mode: WindowProxyMode = .card, rendering: ProxyRendering = .combined)

    public enum ProxyRendering: String, Codable, Equatable, Sendable {
        case native
        case shader
        case combined
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct WindowSettingsFile: Sendable {
    // --- [STATE]

    let path: FilePath
    let defaults: WindowSettings

    private static let sections: Set<WindowSettings.CodingKeys> = [.policy, .input, .overlays, .socket]

    // --- [PERSISTENCE]

    func load() throws(WindowControlError) -> WindowSettings? {
        let classify: (any Error) -> WindowControlError.Reason = { error in .statePersistenceFailed(path: path, cause: error as NSError) }
        return try WindowControlError.catching(as: classify) {
            let url = path.url
            return try url.ifPresent {
                let stored = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: url))
                let base = try fields(of: defaults)
                let merged = stored.reduce(into: base) { result, entry in
                    let (key, value) = entry
                    result[key] =
                        switch (base[key], value) {
                        case (.object(let fields), .object(let edits)) where WindowSettings.CodingKeys(rawValue: key).map(Self.sections.contains) == true:
                            .object(fields.merging(edits) { _, edit in edit })
                        case (_, _): value
                        }
                }
                return try JSONDecoder().decode(WindowSettings.self, from: JSONEncoder().encode(merged))
            }
        }
    }

    func save(_ settings: WindowSettings) throws(WindowControlError) {
        let classify: (any Error) -> WindowControlError.Reason = { error in .statePersistenceFailed(path: path, cause: error as NSError) }
        try WindowControlError.catching(as: classify) {
            let base = try fields(of: defaults)
            let current = try fields(of: settings)
            let changed = Set(
                [
                    defaults.policy != settings.policy ? WindowSettings.CodingKeys.policy : nil, defaults.bindings != settings.bindings ? .bindings : nil,
                    defaults.rules != settings.rules ? .rules : nil, defaults.zones != settings.zones ? .zones : nil, defaults.input != settings.input ? .input : nil,
                    defaults.overlays != settings.overlays ? .overlays : nil, defaults.motion != settings.motion ? .motion : nil, defaults.socket != settings.socket ? .socket : nil
                ].compactMap(\.self))
            let delta: [String: JSONValue] = Dictionary(
                uniqueKeysWithValues: changed.compactMap { field -> (String, JSONValue)? in
                    let key = field.rawValue
                    let changed: JSONValue? =
                        switch (base[key], current[key]) {
                        case (.object(let original), .object(let edited)) where Self.sections.contains(field): Self.changes(from: original, to: edited).map(JSONValue.object)
                        case (let original, let edited): original == edited ? nil : edited ?? .null
                        }
                    return changed.map { value in (key, value) }
                })
            try path.url.writeAtomically(JSONLines.encode(delta, using: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])))
        }
    }

    private func fields(of settings: WindowSettings) throws(any Error) -> [String: JSONValue] { try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(settings)) }

    private static func changes(from base: [String: JSONValue], to current: [String: JSONValue]) -> [String: JSONValue]? {
        let fields = Dictionary(
            uniqueKeysWithValues: Set(base.keys).union(current.keys).compactMap { key -> (String, JSONValue)? in
                let (old, new) = (base[key], current[key])
                return old == new ? nil : (key, new ?? .null)
            })
        return fields.isEmpty ? nil : fields
    }
}
