private import Algorithms
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable struct Profile: Identifiable, PreferenceRecord {
    let id: Tagged<Profile, UUID>
    var name: String
    @JSONDocument var settings = PointerSettings()
}

@DefaultedCodable struct Profiles: PreferenceRecord {
    enum Scope: Hashable, Sendable {
        case shared
        case profile(Profile.ID)
        case application(String)
        case device
    }

    @DefaultedCodable fileprivate struct Assignment: Identifiable, PreferenceRecord {
        let id: Device.ID
        var profile: Profile.ID?
    }

    @JSONDocument var shared = PointerSettings()
    private var entries: IdentifiedArrayOf<JSONDocument<Profile>> = []
    private var assignments: IdentifiedArrayOf<JSONDocument<Assignment>> = []
    private var overrides: [String: JSONDocument<PointerSettings>] = [:]

    var named: IdentifiedArrayOf<Profile> { IdentifiedArray(uniqueElements: entries.lazy.map(\.known)) }
    var applications: [String: PointerSettings] { overrides.mapValues(\.known) }

    init() {}

    init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        _shared = try values.decode(forKey: .shared, default: _shared)
        entries = try values.decode(forKey: .entries, default: entries)
        assignments = try values.decode(forKey: .assignments, default: assignments)
        overrides = try values.decode(forKey: .overrides, default: overrides).filter { $0.value != JSONDocument(PointerSettings()) }
        let orphan = assignments.indexed().firstNonNil { index, assignment in assignment.known.profile.flatMap { id in entries.index(id: id) == nil ? (index, id) : nil } }
        switch orphan {
        case (let index, let id)?:
            let path = values.codingPath + [CodingKeys.assignments, index.codingKey]
            throw DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "Device \(assignments[index].id) refers to missing profile \(id)"))
        case nil: break
        }
    }

    // --- [ASSIGNMENTS]

    @discardableResult mutating func create(_ name: String) -> Profile.ID {
        let profile = Profile(id: Tagged(UUID()), name: name)
        entries.append(JSONDocument(profile))
        return profile.id
    }

    mutating func rename(_ id: Profile.ID, to name: String) { entries[id: id]?.known.name = name }

    mutating func restore(_ id: Profile.ID, from prior: Self) throws(SettingsStore.Failure) { entries[id: id] = try SettingsStore.Failure.require(prior.entries[id: id], or: .profileNotFound(id)) }

    mutating func remove(_ id: Profile.ID) {
        entries.remove(id: id)
        assignments.indices.filter { assignments[$0].known.profile == id }.forEach { assignments[$0].known.profile = nil }
    }

    func profile(for device: Device.ID) -> Profile.ID? { assignments[id: device]?.known.profile }

    mutating func assign(_ profile: Profile.ID?, to device: Device.ID) {
        switch profile {
        case let id? where entries.index(id: id) == nil: break
        default:
            let prior = assignments.remove(id: device)
            assignments.append(JSONDocument(Assignment(id: device, profile: profile), keeping: prior))
        }
    }

    mutating func register(_ device: Device.ID, peers: Set<Device.ID>) {
        switch assignments[id: device] {
        case nil:
            let inherited = assignments.reversed().firstNonNil { peers.contains($0.id) ? $0.known.profile : nil }
            assign(inherited, to: device)
        case .some: break
        }
    }

    // --- [OVERRIDES]

    func resolve<Value>(_ field: KeyPath<PointerSettings, Value?>, for device: Device.ID, application: String? = nil, observed: PointerSettings = .init()) -> (value: Value, source: Scope)? {
        resolve(field, in: application.map(Scope.application) ?? inherited(by: device), for: device, observed: observed)
    }

    func resolve<Value>(_ field: KeyPath<PointerSettings, Value?>, in scope: Scope, for device: Device.ID?, observed: PointerSettings) -> (value: Value, source: Scope)? {
        sequence(first: scope) { layer -> Scope? in
            switch layer {
            case .application: inherited(by: device)
            case .profile: .shared
            case .shared: .device
            case .device: nil
            }
        }.firstNonNil { layer in settings(in: layer, observed: observed)[keyPath: field].map { (value: $0, source: layer) } }
    }

    private func inherited(by device: Device.ID?) -> Scope { device.flatMap(profile(for:)).map(Scope.profile) ?? .shared }

    func settings(in scope: Scope, observed: PointerSettings = .init()) -> PointerSettings {
        switch scope {
        case .application(let bundle): overrides[bundle]?.known ?? .init()
        case .profile(let id): entries[id: id]?.known.settings ?? .init()
        case .shared: shared
        case .device: observed
        }
    }

    mutating func set<Value>(_ value: Value?, for field: WritableKeyPath<PointerSettings, Value?>, in scope: Scope) {
        switch scope {
        case .application(let bundle):
            let empty = JSONDocument(PointerSettings())
            var document = overrides[bundle] ?? empty
            document.known[keyPath: field] = value
            overrides[bundle] = document == empty ? nil : document
        case .profile(let id): entries[id: id]?.known.settings[keyPath: field] = value
        case .shared: shared[keyPath: field] = value
        case .device: break
        }
    }

    mutating func remove(application: String) { overrides[application] = nil }
}
