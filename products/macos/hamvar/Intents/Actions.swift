public import AppIntents
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Commands: Sendable {
    public enum Catalog: Sendable {
        case actions
        case macros
        case configurations
    }

    public enum Request: Sendable {
        case panel
        case run(Catalog, String)
        case variable(String, Int)
        case connection(UUID, Bool)
        case control(UUID, Snapshot.Device.Control.Kind, Int)
        case playback(TransportAction, application: String?, trackIdentifier: String?)
    }

    public let options: @MainActor @Sendable (Catalog) throws(CancellationError) -> [(id: String, title: String)]
    public let perform: @MainActor @Sendable (Request) async throws(any Error) -> Void
}

private struct Choices: DynamicOptionsProvider {
    @Dependency private var commands: Commands
    let catalog: Commands.Catalog

    init(_ catalog: Commands.Catalog) { self.catalog = catalog }

    func results() async throws(CancellationError) -> IntentItemCollection<String> {
        let options = try await commands.options(catalog)
        let groups = Dictionary(grouping: options, by: \.title)
        let items = options.map { option in IntentItem(option.id, title: "\(option.title)", subtitle: groups[option.title]?.count == 1 ? nil : "\(option.id)") }
        return IntentItemCollection(sections: [.init(items: items)])
    }
}

struct MacroEntity: AppEntity {
    struct MacroQuery: EntityStringQuery, EnumerableEntityQuery {
        static let allowedExecutionTargets: IntentExecutionTargets = .main
        @Dependency private var commands: Commands

        func allEntities() async throws(CancellationError) -> [MacroEntity] { try await commands.options(.macros).map { MacroEntity(id: $0.id, name: $0.title) } }

        func entities(for identifiers: [String]) async throws(CancellationError) -> [MacroEntity] {
            let macros = try await Dictionary(allEntities().lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return identifiers.compactMap { macros[$0] }
        }

        func entities(matching text: String) async throws(CancellationError) -> [MacroEntity] { try await allEntities().filter { $0.name.localizedStandardContains(text) } }
    }

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Macro")
    static let defaultQuery = MacroQuery()

    let id: String
    @Property(title: "Name") var name: String

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

// --- [WIDGETS] -------------------------------------------------------------------------

public struct Batteries: WidgetConfigurationIntent {
    public static let title: LocalizedStringResource = "Batteries"
    @Parameter(title: "Devices") public var devices: [DeviceEntity]?

    public init() {}
}

public struct SelectedDevice: WidgetConfigurationIntent {
    public static let title: LocalizedStringResource = "Device"
    @Parameter(title: "Device") public var device: DeviceEntity?

    public init() {}
}

// --- [SHORTCUTS] -----------------------------------------------------------------------

public struct ShowPanelIntent: AppIntent {
    public static let title: LocalizedStringResource = "Show Panel"
    public static let description: IntentDescription? = IntentDescription("Opens the floating device panel, even when the menu bar item is hidden.")
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    @Dependency private var commands: Commands

    public init() {}

    public func perform() async throws(any Error) -> some IntentResult {
        try await commands.perform(.panel)
        return .result()
    }
}

struct RunActionIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Action"
    static let description: IntentDescription? = IntentDescription("Runs an available device, window or system action.")
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let supportedModes: IntentModes = [.background]
    @Dependency private var commands: Commands
    @Parameter(title: "Action", optionsProvider: Choices(.actions)) var action: String
    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$action)") }

    func perform() async throws(any Error) -> some IntentResult {
        try await commands.perform(.run(.actions, action))
        return .result()
    }
}

struct RunMacroIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Macro"
    static let description: IntentDescription? = IntentDescription("Starts a saved macro in the current configuration.")
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let supportedModes: IntentModes = [.background]
    @Dependency private var commands: Commands
    @Parameter(title: "Macro") var macro: MacroEntity
    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$macro)") }

    func perform() async throws(any Error) -> some IntentResult {
        try await commands.perform(.run(.macros, macro.id))
        return .result()
    }
}

struct SelectConfigurationIntent: AppIntent {
    static let title: LocalizedStringResource = "Select Configuration"
    static let description: IntentDescription? = IntentDescription("Switches to a saved set of devices, bindings and macros.")
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let supportedModes: IntentModes = [.background]
    @Dependency private var commands: Commands
    @Parameter(title: "Configuration", optionsProvider: Choices(.configurations)) var configuration: String
    static var parameterSummary: some ParameterSummary { Summary("Select \(\.$configuration)") }

    func perform() async throws(any Error) -> some IntentResult {
        try await commands.perform(.run(.configurations, configuration))
        return .result()
    }
}

struct SetVariableIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Variable"
    static let description: IntentDescription? = IntentDescription("Changes an integer value used by binding conditions.")
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let supportedModes: IntentModes = [.background]
    @Dependency private var commands: Commands
    @Parameter(title: "Variable") var variable: String
    @Parameter(title: "Value") var value: Int

    static var parameterSummary: some ParameterSummary { Summary("Set \(\.$variable) to \(\.$value)") }

    func perform() async throws(any Error) -> some IntentResult {
        try await commands.perform(.variable(variable, value))
        return .result()
    }
}

public struct SetConnectionIntent: AppIntent {
    public static let title: LocalizedStringResource = "Set Device Connection"
    public static let description: IntentDescription? = IntentDescription("Connects or disconnects a paired Bluetooth device that supports the change.")
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    @Dependency private var commands: Commands
    @Parameter(title: "Device") public var device: DeviceEntity
    @Parameter(title: "Connect") public var connect: Bool

    public init() {}
    public init(_ device: Snapshot.Device) {
        self.device = DeviceEntity(device)
        connect = !device.connected
    }

    public func perform() async throws(any Error) -> some IntentResult {
        try await commands.perform(.connection(device.id, connect))
        return .result()
    }
}

public struct SetDeviceControlIntent: AppIntent {
    public static let title: LocalizedStringResource = "Change Device Setting"
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let isDiscoverable = false
    @Dependency private var commands: Commands
    @Parameter(title: "Device") public var device: DeviceEntity
    @Parameter(title: "Control") public var control: Snapshot.Device.Control.Kind
    @Parameter(title: "Selection") public var selection: Int

    public init() {}
    public init(_ device: Snapshot.Device, control: Snapshot.Device.Control, choice: Snapshot.Device.Control.Choice) {
        self.device = DeviceEntity(device)
        self.control = control.id
        selection = choice.id
    }

    public func perform() async throws(any Error) -> some IntentResult {
        try await commands.perform(.control(device.id, control, selection))
        return .result()
    }
}

public enum TransportAction: String, AppEnum, Sendable {
    case back, play, pause, forward
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Playback Control")
    public static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.back: "Skip Backward", .play: "Play", .pause: "Pause", .forward: "Skip Forward"]
}

public struct PlaybackIntent: AppIntent {
    public static let title: LocalizedStringResource = "Control Playback"
    public static let description: IntentDescription? = IntentDescription("Plays, pauses or skips by the interval set in Visual Indicators.")
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    @Dependency private var commands: Commands
    @Parameter(title: "Control") public var action: TransportAction

    @Parameter(title: "Player") private var application: String?
    @Parameter(title: "Track Identifier") private var trackIdentifier: String?

    public static var parameterSummary: some ParameterSummary { Summary("\(\.$action)") }

    public init() {}
    public init(_ action: TransportAction, track: Snapshot.Track) {
        self.action = action
        application = track.application
        trackIdentifier = track.identifier
    }

    public func perform() async throws(any Error) -> some IntentResult {
        try await commands.perform(.playback(action, application: application, trackIdentifier: trackIdentifier))
        return .result()
    }
}

public struct IndicatorFilter: SetFocusFilterIntent {
    public static let title: LocalizedStringResource = "Silence Indicators and Alerts"
    public static let description: IntentDescription? = IntentDescription("Chooses which displays and alerts to silence while this Focus is on.")
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    @Parameter(title: "Silence Indicators", default: true) public var indicators: Bool
    @Parameter(title: "Silence Alerts", default: true) public var alerts: Bool

    public init() {}

    public var displayRepresentation: DisplayRepresentation {
        indicators ? (alerts ? "Silence indicators and alerts" : "Silence indicators") : (alerts ? "Silence alerts" : "Allow indicators and alerts")
    }

    public func perform() -> some IntentResult { .result() }
}

public struct Shortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ShowPanelIntent(), phrases: ["Show \(.applicationName)"], shortTitle: "Show Panel", systemImageName: "computermouse")
        AppShortcut(intent: RunMacroIntent(), phrases: ["Run \(\.$macro) in \(.applicationName)", "Run a macro in \(.applicationName)"], shortTitle: "Run Macro", systemImageName: "play.rectangle")
    }
}
