private import Algorithms
public import Encoding
private import IdentifiedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public protocol SettingsProfile: Codable, Equatable, Identifiable, Sendable where ID: Codable & Sendable {
    associatedtype Settings: Codable, Equatable, Sendable
    static var initialSettings: Settings { get }
    var settings: Settings { get set }
    var name: String { get set }
    init(name: String)
}

@DefaultedCodable public struct ScopedSettings<Profile: SettingsProfile, Device: Hashable & Codable & Sendable, Application: Hashable & Codable & Sendable>: Equatable, Sendable {
    public enum Scope: Hashable, Sendable {
        case shared
        case profile(Profile.ID)
        case application(Application)
        case device
    }

    @DefaultedCodable fileprivate struct Assignment: Equatable, Identifiable, Sendable {
        let id: Device
        var profile: Profile.ID?
    }

    @JSONDocument public var shared = Profile.initialSettings
    private var entries: IdentifiedArrayOf<JSONDocument<Profile>> = []
    private var assignments: IdentifiedArrayOf<JSONDocument<Assignment>> = []
    private var overrides: [Application: JSONDocument<Profile.Settings>] = [:]

    public init() {}

    public var isEmpty: Bool { entries.isEmpty && assignments.isEmpty && overrides.isEmpty && shared == Profile.initialSettings }
    public var named: some RandomAccessCollection<Profile> { entries.elements.lazy.map(\.known) }
    public var applications: [Application: Profile.Settings] { overrides.mapValues(\.known) }

    public subscript(id: Profile.ID) -> Profile? { entries[id: id]?.known }

    // --- [ASSIGNMENTS]

    @discardableResult public mutating func create(_ name: String) -> Profile.ID {
        let profile = Profile(name: name)
        entries.append(JSONDocument(profile))
        return profile.id
    }

    public mutating func rename(_ id: Profile.ID, to name: String) { entries[id: id]?.known.name = name }

    public mutating func restore<Failure: Error>(_ id: Profile.ID, from prior: Self, or missing: @autoclosure () -> Failure) throws(Failure) {
        switch prior.entries[id: id] {
        case let profile?: entries[id: id] = profile
        case nil: throw missing()
        }
    }

    public mutating func remove(_ id: Profile.ID) {
        entries.remove(id: id)
        assignments = IdentifiedArray(uniqueElements: assignments.map { entry in entry.known.profile == id ? JSONDocument(Assignment(id: entry.id), keeping: entry) : entry })
    }

    public func profile(for device: Device) -> Profile.ID? { assignments[id: device]?.known.profile.flatMap { id in entries[id: id]?.id } }

    public mutating func assign(_ profile: Profile.ID?, to device: Device) {
        let prior = assignments.remove(id: device)
        assignments.append(JSONDocument(Assignment(id: device, profile: profile), keeping: prior))
    }

    public mutating func register(_ peers: Set<Device>) {
        let inherited = assignments.reversed().firstNonNil { peers.contains($0.id) ? $0.known.profile : nil }
        assignments.append(contentsOf: peers.subtracting(assignments.ids).map { JSONDocument(Assignment(id: $0, profile: inherited)) })
    }

    public mutating func replace(_ prior: Device, with device: Device) {
        let removed = assignments.remove(id: prior)
        let destination = assignments[id: device]
        let inherited = destination?.known.profile ?? removed?.known.profile
        assignments[id: device] = (destination ?? removed).map { JSONDocument(Assignment(id: device, profile: inherited), keeping: $0) }
    }

    // --- [OVERRIDES]

    public func resolve<Value>(
        _ field: KeyPath<Profile.Settings, Value?>, for device: Device, application: Application? = nil, observed: Profile.Settings = Profile.initialSettings
    ) -> (value: Value, source: Scope)? { resolve(field, in: application.map(Scope.application) ?? inherited(by: device), for: device, observed: observed) }

    public func resolve<Value>(_ field: KeyPath<Profile.Settings, Value?>, in scope: Scope, for device: Device?, observed: Profile.Settings) -> (value: Value, source: Scope)? {
        sequence(first: scope) { layer -> Scope? in
            switch layer {
            case .application: inherited(by: device)
            case .profile: .shared
            case .shared: .device
            case .device: nil
            }
        }.firstNonNil { layer in settings(in: layer, observed: observed)[keyPath: field].map { (value: $0, source: layer) } }
    }

    private func inherited(by device: Device?) -> Scope { device.flatMap(profile(for:)).map(Scope.profile) ?? .shared }

    public func settings(in scope: Scope, observed: Profile.Settings = Profile.initialSettings) -> Profile.Settings {
        switch scope {
        case .application(let bundle): overrides[bundle]?.known ?? Profile.initialSettings
        case .profile(let id): entries[id: id]?.known.settings ?? Profile.initialSettings
        case .shared: shared
        case .device: observed
        }
    }

    public mutating func set<Value>(_ value: Value?, for field: WritableKeyPath<Profile.Settings, Value?>, in scope: Scope) {
        switch scope {
        case .application(let bundle):
            let empty = JSONDocument(Profile.initialSettings)
            var document = overrides[bundle] ?? empty
            document.known[keyPath: field] = value
            overrides[bundle] = document == empty ? nil : document
        case .profile(let id): entries[id: id]?.known.settings[keyPath: field] = value
        case .shared: shared[keyPath: field] = value
        case .device: break
        }
    }

    public mutating func remove(application: Application) { overrides[application] = nil }
}
