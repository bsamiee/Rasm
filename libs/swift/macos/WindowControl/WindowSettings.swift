internal import CasePathsCore
public import Color
public import Desktop
public import Encoding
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
        @Seconds public var duration: Duration
        @Seconds public var interval: Duration?

        public init(duration: Duration = .milliseconds(180), interval: Duration? = nil) {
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
                let (accepted, refused) = readable(stored, over: try value(of: defaults), within: \.self)
                return (try settings(changedBy: accepted ?? .object([:])), refused)
            }
        }
    }

    func save(_ settings: WindowSettings) throws(WindowControlError) {
        try storing {
            let refused = try stored().flatMap { stored throws(any Error) in readable(stored, over: try value(of: defaults), within: \.self).refused }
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

    private func readable(_ patch: JSONValue, over held: JSONValue?, within wrap: @escaping (JSONValue) -> JSONValue) -> (accepted: JSONValue?, refused: JSONValue?) {
        let replacement: JSONValue =
            switch (patch, held) {
            case (.object(let fields), .object(let held)?): .object(held.mapValues { _ in .null }.merging(fields) { _, stated in stated })
            case (_, _): patch
            }
        switch (isRead(wrap(patch)) ? patch : isRead(wrap(replacement)) ? replacement : nil, patch) {
        case (let accepted?, _): return (accepted, nil)
        case (nil, .object(let fields)) where !fields.isEmpty:
            let parts = fields.map { key, value in (key, readable(value, over: held?[key]) { inner in wrap(.object([key: inner])) }) }
            let accepted = parts.compactMap { key, part in part.accepted.map { value in (key, value) } }
            let refused = parts.compactMap { key, part in part.refused.map { value in (key, value) } }
            return (accepted.isEmpty ? nil : .object(Dictionary(uniqueKeysWithValues: accepted)), refused.isEmpty ? nil : .object(Dictionary(uniqueKeysWithValues: refused)))
        case (nil, _): return (nil, patch)
        }
    }

    private func isRead(_ patch: JSONValue) -> Bool {
        func holds(_ value: JSONValue?, _ patch: JSONValue) -> Bool {
            switch (value, patch) {
            case (.object(let held)?, .object(let fields)): fields.allSatisfy { key, field in holds(held[key], field) }
            case (_, .null): true
            case (_, _): value != nil && value != .null
            }
        }
        return holds(Result { try value(of: settings(changedBy: patch)) }[case: \.success], patch)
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
