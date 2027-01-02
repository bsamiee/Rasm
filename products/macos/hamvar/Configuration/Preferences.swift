internal import Containers
internal import Encoding
internal import Files
internal import Foundation
internal import HIDDevices
internal import HamvarIntents
internal import Host
private import Hosting
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct ApplicationPreferences: Equatable, Sendable {
    enum Battery: String, CaseIterable, Codable, Sendable {
        case never
        case whenLow
        case always

        func showing(_ isShown: Bool) -> Self {
            switch (isShown, self) {
            case (false, _): .never
            case (true, .never): .always
            case (true, .whenLow), (true, .always): self
            }
        }
    }

    var battery = Battery.whenLow
    var appleScript = true
    var indicators = HUDSettings()
    var window = Usage.Window.fortnight
    var widgetLifetime: TimeInterval = 60 * 60
    var actionIdentifiers: [ActionOption.ID: UUID] = [:]
    var controlIdentifiers: [UUID: [Snapshot.Device.Control.Selection: UUID]] = [:]
}

@DefaultedCodable nonisolated struct Profile: SettingsProfile {
    static var initialSettings: PointerSettings { PointerSettings() }
    let id: Tagged<Profile, UUID>
    var name: String
    @JSONDocument var settings = Self.initialSettings

    init(name: String) { (id, self.name) = (Tagged(UUID()), name) }
}

@DefaultedCodable nonisolated struct Preferences: Equatable, Sendable {
    enum Schema: String, Codable, Sendable { case configuration = "configuration/1" }

    let schema: Schema
    @JSONDocument var profiles = ScopedSettings<Profile, Device.ID, String>()
    @JSONDocument var devices = DeviceSettings()
    @JSONDocument var keyboard = KeyboardSettings()
    @JSONDocument var snapshot = RuleSnapshot<ActionValue>.standard
    @JSONDocument var macros = MacroSettings()
    var imported: MappingProfiles? = nil
    @JSONDocument var windows = WindowSettings()
    @JSONDocument var audio = AudioSettings()
    @JSONDocument var input = InputSettings()

    init() { schema = .configuration }
}

@DomainError nonisolated enum SettingsError {
    case profileNotFound(Profile.ID)
    case file(FileError)
}

extension Devices {
    nonisolated struct Timing: Sendable {
        var request: Duration = .seconds(3)
        var connection: Duration = .seconds(15)
        var confirmation: Duration = .milliseconds(400)
        var saving: Duration = .seconds(1)
        var retries: UInt = 1
        var capacity = HIDConnection.Selection().capacity
        var services = DeviceRefreshPolicy()
        var scan = BluetoothPeripheral.ScanOptions()
        var batteryHistory: TimeInterval = 48 * 60 * 60
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    func replace(_ prior: Device.ID, with id: Device.ID) {
        let replacements: [ActionValue: ActionValue] = [.connect(prior): .connect(id), .disconnect(prior): .disconnect(id)]
        func action(_ value: ActionValue) -> ActionValue { replacements[value] ?? value }
        func step(_ original: JSONDocument<Macro<ActionValue, ActionConcurrencyPolicy>.Step>) -> JSONDocument<Macro<ActionValue, ActionConcurrencyPolicy>.Step> {
            var document = original
            switch original.known.operation {
            case .action(var output, let target):
                output.action = action(output.action)
                output.condition = output.condition.replacingDevice(prior.rawValue, with: id.rawValue)
                document.known.operation = .action(output, target: target)
            case .onlyIf(let condition, let children): document.known.operation = .onlyIf(condition.replacingDevice(prior.rawValue, with: id.rawValue), children.map(step))
            case .times(let count, let children): document.known.operation = .times(count, children.map(step))
            case .wait: return original
            }
            return document
        }
        var preferences = store.value
        preferences.devices.replace(prior, with: id)
        preferences.profiles.replace(prior, with: id)
        preferences.keyboard.replace(prior, with: id)
        preferences.snapshot.replaceDevice(prior.rawValue, with: id.rawValue, action: action)
        let entries = preferences.imported?.entries.indices ?? 0..<0
        entries.forEach { preferences.imported?.entries[$0].snapshot?.known.replaceDevice(prior.rawValue, with: id.rawValue, action: action) }
        preferences.macros.entries.ids.forEach { key in
            let steps = preferences.macros.entries[id: key]?.known.steps.map(step) ?? []
            preferences.macros.entries[id: key]?.known.steps = steps
        }
        func content(_ item: SlotContent) -> SlotContent {
            switch item {
            case .action(let value): .action(action(value))
            case .submenu(let title, let children): .submenu(title, children.map { .init(id: $0.id, content: content($0.content)) })
            case .empty, .value: item
            }
        }
        let menu = preferences.macros.radialMenu
        preferences.macros.radialMenu.assign(menu.slots.map { content($0.content) }, in: nil)
        menu.overrides.forEach { scope, slots in slots.forEach { key, item in preferences.macros.radialMenu[slot: key, in: scope] = content(item) } }
        store.value = preferences
        usage.replace(prior, with: id)
        var local = settings.value
        let controls = local.controlIdentifiers.removeValue(forKey: prior.rawValue)
        local.controlIdentifiers[id.rawValue] = local.controlIdentifiers[id.rawValue].map { $0.merging(controls ?? [:], uniquingKeysWith: { kept, _ in kept }) } ?? controls
        replacements.forEach { old, new in
            let saved = local.actionIdentifiers.removeValue(forKey: .action(old))
            local.actionIdentifiers[.action(new)] = local.actionIdentifiers[.action(new)] ?? saved
        }
        settings.value = local
    }
}

extension DocumentModel<Preferences> {
    convenience init() {
        self.init(
            .file(AppIdentity.current.state.appending(component: "settings.json")), initial: Preferences(),
            options: .init(
                versionLimit: 20, observesExternalChanges: true, isUndoRegistrationEnabled: true,
                format: .json(encoder: JSONEncoder(outputFormatting: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), endsWithNewline: true)), catalog: ("configurations", .standard))
    }

    func restore(_ profile: Profile.ID, from version: FileVersion) async throws(SettingsError) {
        let prior = await Result { () async throws(FileError) in try await contents(of: version.url).profiles }
        try profiles.restore(profile, from: prior.mapError(SettingsError.file).get(), or: SettingsError.profileNotFound(profile))
        do throws(FileError) { try await save() } catch { throw .file(error) }
    }
}
