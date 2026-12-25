internal import CasePathsCore
public import Color
public import Desktop
internal import Encoding
internal import Files
internal import Foundation
public import JSONRPC
public import Keyboard
internal import System
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowSettings: Codable, Equatable, Sendable {
    public struct Input: Codable, Equatable, Sendable {
        public var eventTap = EventTapPolicy.default
        public var multitouch = MultitouchPolicy.default
        public var windows = WindowFilterPolicy(excludedTags: [], minimumAlpha: .zero)
        public var hyperKey: HyperKeyPolicy?
        public var symbolicHotKeys: Set<UInt32> = []
        @Seconds public var reservedShortcutCacheTTL: Duration = .seconds(30)

        public init() {}

        fileprivate mutating func clamp() {
            eventTap.clamp()
            multitouch.clamp()
            reservedShortcutCacheTTL = max(.zero, reservedShortcutCacheTTL)
        }
    }

    public struct Overlays: Codable, Equatable, Sendable {
        public var radial = RadialMenuConfiguration()
        public var zones = ZonePreviewConfiguration()
        public var focusBorder = FocusBorderConfiguration()
        public var navigation = WorkspaceNavigationConfiguration()
        public var switcher = SwitcherConfiguration()
        public var proxy = WindowProxyStyle()
        public var glassVariant: Int?
        public var forcesActiveAppearance = false
        public var proxyPixelBudget: Int?
        public var lockScreenLevel: Int32?
        public var accent = WindowAccent.system
        public var avoidsOccupiedMenuBar = true
        public var notchToasts = false

        public init() {}

        fileprivate mutating func clamp() {
            (radial, navigation) = (radial.clamped, navigation.clamped)
            focusBorder.clamp()
            zones.clamp()
            switcher.clamp()
            proxy.clamp()
        }
    }

    public struct Socket: Codable, Equatable, Sendable {
        public var enabled = true
        @Seconds public var requestTimeout: Duration? = nil
        public var server = JSONRPC::Server.Configuration()

        public init() {}

        fileprivate mutating func clamp() { requestTimeout = requestTimeout.map { duration in max(.zero, duration) } }
    }

    public static let `default` = Self()

    public var policy: DesktopPolicy { didSet { policy.clamp() } }
    public var bindings = BindingStore<KeyChord>()
    public var rules = RuleMatcher()
    public var zones = ZoneStore()
    public var input = Input() { didSet { input.clamp() } }
    public var overlays = Overlays() { didSet { overlays.clamp() } }
    public var motion = WindowMotion.instant
    public var socket = Socket() { didSet { socket.clamp() } }

    public init(policy: DesktopPolicy = .standard, shortcuts: [KeyChord: WindowCommand] = [:]) {
        self.policy = policy
        self.shortcuts = shortcuts
        clamp()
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
        input.clamp()
        overlays.clamp()
        socket.clamp()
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

    public struct Timing: Codable, Equatable, Sendable {
        @Seconds public var duration = Duration.milliseconds(180)
        @Seconds public var interval = Duration.milliseconds(16)

        public init() {}

        public init(duration: Duration, interval: Duration = Self().interval) {
            self.duration = duration
            self.interval = interval
        }
    }

    case instant
    case frame(timing: Timing = Timing())
    case proxy(timing: Timing = Timing(), mode: WindowProxyMode = .card, rendering: ProxyRendering = .combined)
}

struct WindowSettingsFile: Sendable {
    let path: FilePath
    let defaults: WindowSettings

    func load() throws(WindowControlError) -> (settings: WindowSettings, refused: JSONValue?)? {
        try storing {
            try stored().map { stored throws(any Error) in
                let (accepted, refused) = readable(stored, within: \.self)
                return (try settings(changedBy: accepted ?? .object([:])), refused)
            }
        }
    }

    func save(_ settings: WindowSettings) throws(WindowControlError) {
        try storing {
            let refused = try stored().flatMap { stored in readable(stored, within: \.self).refused }
            let changes = try value(of: defaults).patch(to: value(of: settings)).flatMap { patch in meaningful(patch, within: \.self) }
            let kept = [refused, changes].compactMap(\.self).reduce(.object([:]), joined)
            try path.url.writeAtomically(JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encodeLine(kept))
        }
    }

    private func stored() throws(any Error) -> JSONValue? {
        let url = path.url
        return try url.ifPresent {
            let decoder = JSONDecoder()
            decoder.allowsJSON5 = true
            return try decoder.decode(JSONValue.self, from: Data(contentsOf: url))
        }
    }

    private func readable(_ patch: JSONValue, within wrap: @escaping (JSONValue) -> JSONValue) -> (accepted: JSONValue?, refused: JSONValue?) {
        switch (Result { try settings(changedBy: wrap(patch)) }, patch) {
        case (.success, _): return (patch, nil)
        case (.failure, .object(let fields)):
            let parts = fields.map { key, value in (key, readable(value) { inner in wrap(.object([key: inner])) }) }
            let accepted = parts.compactMap { key, part in part.accepted.map { value in (key, value) } }
            let refused = parts.compactMap { key, part in part.refused.map { value in (key, value) } }
            return (accepted.isEmpty ? nil : .object(Dictionary(uniqueKeysWithValues: accepted)), refused.isEmpty ? nil : .object(Dictionary(uniqueKeysWithValues: refused)))
        case (.failure, _): return (nil, patch)
        }
    }

    private func joined(_ lhs: JSONValue, _ rhs: JSONValue) -> JSONValue {
        switch (lhs, rhs) {
        case (.object(let lhs), .object(let rhs)): .object(lhs.merging(rhs, uniquingKeysWith: joined))
        case (_, _): rhs
        }
    }

    private func meaningful(_ patch: JSONValue, within wrap: @escaping (JSONValue) -> JSONValue) -> JSONValue? {
        switch patch {
        case .object(let fields):
            let kept = Dictionary(uniqueKeysWithValues: fields.compactMap { key, value in meaningful(value) { inner in wrap(.object([key: inner])) }.map { value in (key, value) } })
            return kept.isEmpty ? nil : .object(kept)
        default: return Result { try settings(changedBy: wrap(patch)) }[case: \.success] == defaults ? nil : patch
        }
    }

    private func settings(changedBy changes: JSONValue) throws(any Error) -> WindowSettings {
        var changed = try JSONDecoder().decode(WindowSettings.self, from: JSONEncoder().encode(value(of: defaults).applying(changes)))
        changed.clamp()
        return changed
    }

    private func value(of settings: WindowSettings) throws(any Error) -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(settings)) }

    private func storing<Value>(_ body: () throws(any Error) -> Value) throws(WindowControlError) -> Value {
        try WindowControlError.catching(body()) { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }
    }
}
