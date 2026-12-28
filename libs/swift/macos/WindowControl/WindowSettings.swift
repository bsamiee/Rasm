internal import Algorithms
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
        public var eventBufferCapacity = 256
        @Seconds public var reservedShortcutCacheTTL: Duration = .seconds(30)
        @Seconds public var windowNotificationRetryInterval: Duration = .milliseconds(100)

        public init() {}

        fileprivate mutating func clamp() {
            eventTap.clamp()
            multitouch.clamp()
            eventBufferCapacity = max(1, eventBufferCapacity)
            reservedShortcutCacheTTL = max(.zero, reservedShortcutCacheTTL)
            windowNotificationRetryInterval = windowNotificationRetryInterval > .zero ? windowNotificationRetryInterval : Self().windowNotificationRetryInterval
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
        get { Dictionary(uniqueKeysWithValues: bindings.bindings.lazy.map { link in (link.trigger, link.command) }) }
        set {
            let existing = bindings.bindings.keyed(by: \.trigger)
            bindings = BindingStore(
                bindings: newValue.sorted { lhs, rhs in lhs.key.description < rhs.key.description }.map { key, command in
                    let present = existing[key]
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
                let base = try document(defaults)
                let (accepted, refused) = readable(stored, over: base)
                return (try settings(from: accepted.map(base.applying) ?? base), refused)
            }
        }
    }

    func save(_ settings: WindowSettings) throws(WindowControlError) {
        try storing {
            let stored = try stored()
            let base = try document(defaults)
            let refused = stored.flatMap { readable($0, over: base).refused }
            let edits = try base.patch(to: document(settings)).flatMap { changes(in: $0, over: base, within: \.self) }
            let kept = [refused, edits].compactMap(\.self).reduce(.object([:]), joined)
            try path.url.writeAtomically(JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encodeLine(kept))
        }
    }

    private func document(_ settings: WindowSettings) throws(CodingError) -> JSONValue { try JSONValue.object([:]).applying(JSONValue(encoding: settings)) }

    private func changes(in patch: JSONValue, over base: JSONValue, within wrap: (JSONValue) -> JSONValue) -> JSONValue? {
        switch patch {
        case .object(let fields) where !fields.isEmpty: object(containing: fields.compactMapKeyedValues { key, value in changes(in: value, over: base) { inner in wrap(.object([key: inner])) } })
        case .array where (try? settings(from: base.applying(wrap(patch)))) == defaults: nil
        default: patch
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

    private func readable(_ patch: JSONValue, over base: JSONValue) -> (accepted: JSONValue?, refused: JSONValue?) {
        func partition(_ patch: JSONValue, over held: JSONValue?, at path: [String]) -> (accepted: JSONValue?, refused: JSONValue?) {
            func read(_ candidate: JSONValue) -> (accepted: JSONValue?, refused: JSONValue?)? {
                let wrapped = path.reversed().reduce(candidate) { inner, key in .object([key: inner]) }
                let decoded = try? JSONValue(encoding: settings(from: base.applying(wrapped)))
                return decoded.map { document in recognized(candidate, over: held, as: path.reduce(Optional(document)) { value, key in value?[key] }) }
            }
            let result = read(patch) ?? patch.object.flatMap { fields in held?.object.flatMap { base in read(.object(base.mapValues { _ in .null }.merging(fields) { _, stated in stated })) } }
            switch (result, patch) {
            case (let result?, _): return result
            case (nil, .object(let fields)) where !fields.isEmpty:
                let parts = fields.mapKeyedValues { key, value in partition(value, over: held?[key], at: path + [key]) }
                return (object(containing: parts.compactMapValues(\.accepted)), object(containing: parts.compactMapValues(\.refused)))
            case (nil, _): return (nil, patch)
            }
        }
        return partition(patch, over: base, at: [])
    }

    private func object(containing fields: [String: JSONValue]) -> JSONValue? { fields.first.map { _ in .object(fields) } }

    private func recognized(_ patch: JSONValue, over base: JSONValue?, as value: JSONValue?) -> (accepted: JSONValue?, refused: JSONValue?) {
        switch (value, patch) {
        case (.object(let held)?, .object(let fields)):
            let parts = fields.mapKeyedValues { key, field in recognized(field, over: base?[key], as: held[key]) }
            return (.object(parts.compactMapValues(\.accepted)), object(containing: parts.compactMapValues(\.refused)))
        case (.array(let held)?, .array(let fields))
        where held.count == fields.count
            && (zip(held, fields).allSatisfy { observed, field in recognized(field, over: nil, as: observed).refused == nil }
                || Dictionary(grouping: held, by: \.self).mapValues(\.count) == Dictionary(grouping: fields, by: \.self).mapValues(\.count)):
            return (patch, nil)
        case (_, .null) where base != nil || value == .null: return (patch, nil)
        case (_, .object), (_, .array), (_, .null), (nil, _), (.null?, _): return (nil, patch)
        default: return (patch, nil)
        }
    }

    private func joined(_ lhs: JSONValue, _ rhs: JSONValue) -> JSONValue {
        switch (lhs, rhs) {
        case (.object(let lhs), .object(let rhs)): .object(lhs.merging(rhs, uniquingKeysWith: joined))
        case (_, _): rhs
        }
    }

    private func settings(from value: JSONValue) throws(CodingError) -> WindowSettings {
        var changed: WindowSettings = try value.decoded()
        changed.clamp()
        return changed
    }

    private func storing<Value>(_ body: () throws(any Error) -> Value) throws(WindowControlError) -> Value {
        try WindowControlError.catching(body()) { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }
    }
}
