public import AppIntents
private import Encoding
public import Foundation
private import MemberwiseInit
public import NowPlaying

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
        case connection(device: UUID, connect: Bool)
        case control(device: UUID, selection: Snapshot.Device.Control.Selection)
        case focus(silencesIndicators: Bool, silencesAlerts: Bool)
        case playback(Playback.Action, application: String?, trackIdentifier: String?)
    }

    public let options: @MainActor @Sendable (Catalog) throws(CancellationError) -> [(id: String, title: String)]
    public let perform: @MainActor @Sendable (Request) async throws(any Error) -> Void
}

protocol CatalogEntity: AppEntity where ID == String {
    static var source: Commands.Catalog { get }
    var name: String { get }
    init(id: String, name: String)
}

extension CatalogEntity { var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: .init("\(name)", bundle: .module)) } }

struct CatalogQuery<Item: CatalogEntity>: EntityStringQuery, EnumerableEntityQuery {
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
    @Dependency private var commands: Commands

    func allEntities() async throws(CancellationError) -> [Item] { try await commands.options(Item.source).map { Item(id: $0.id, name: $0.title) } }

    func entities(for identifiers: [String]) async throws(CancellationError) -> [Item] {
        let options = try await Dictionary(allEntities().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return identifiers.compactMap { options[$0] }
    }

    func entities(matching text: String) async throws(CancellationError) -> [Item] { try await allEntities().filter { $0.name.localizedStandardContains(text) } }
}

@MemberwiseInit(.internal) struct ActionEntity: CatalogEntity {
    static let source = Commands.Catalog.actions
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("Action", bundle: .module))
    static let defaultQuery = CatalogQuery<Self>()
    let id: String
    @Init @Property(title: .init("Name", bundle: .module)) var name: String
}

@MemberwiseInit(.internal) struct MacroEntity: CatalogEntity {
    static let source = Commands.Catalog.macros
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("Macro", bundle: .module))
    static let defaultQuery = CatalogQuery<Self>()
    let id: String
    @Init @Property(title: .init("Name", bundle: .module)) var name: String
}

@MemberwiseInit(.internal) struct ConfigurationEntity: CatalogEntity {
    static let source = Commands.Catalog.configurations
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("Configuration", bundle: .module))
    static let defaultQuery = CatalogQuery<Self>()
    let id: String
    @Init @Property(title: .init("Name", bundle: .module)) var name: String
}

private struct ControlChoice: AppEntity {
    struct Query: EntityQuery {
        func entities(for identifiers: [UUID]) throws(any Error) -> [ControlChoice] {
            let choices = try Snapshot.read()?.devices.flatMap { device in device.controls.flatMap { control in control.choices.map { ControlChoice(device: device.id, choice: $0) } } } ?? []
            let index = Dictionary(choices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return identifiers.compactMap { index[$0] }
        }
    }

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("Device setting", bundle: .module))
    static let defaultQuery = Query()
    let device: UUID
    let choice: Snapshot.Device.Control.Choice

    var id: UUID { choice.identifier }
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: .init("\(choice.name)", bundle: .module), subtitle: choice.id.kind.title) }
}

public struct Batteries: WidgetConfigurationIntent {
    public static let title: LocalizedStringResource = .init("Batteries", bundle: .module)
    @Parameter(title: .init("Devices", bundle: .module)) public var devices: [DeviceEntity]?

    public init() {}
}

public struct SelectedDevice: WidgetConfigurationIntent {
    public static let title: LocalizedStringResource = .init("Device", bundle: .module)
    @Parameter(title: .init("Device", bundle: .module)) public var device: DeviceEntity?

    public init() {}
}

public protocol CommandIntent: AppIntent {
    var commands: Commands { get }
    var request: Commands.Request { get throws }
}

extension CommandIntent {
    public static var allowedExecutionTargets: IntentExecutionTargets { .main }
    public static var supportedModes: IntentModes { [.background] }

    public func perform() async throws(any Error) -> some IntentResult {
        try await commands.perform(request)
        return .result()
    }
}

public struct ShowPanelIntent: CommandIntent {
    public static let title: LocalizedStringResource = .init("Show Panel", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(.init("Opens the floating device panel, even when the menu bar item is hidden.", bundle: .module))
    @Dependency public private(set) var commands: Commands

    public init() {}

    public var request: Commands.Request { .panel }
}

struct RunActionIntent: CommandIntent {
    static let title: LocalizedStringResource = .init("Run Action", bundle: .module)
    static let description: IntentDescription? = IntentDescription(.init("Runs an available device, window or system action.", bundle: .module))
    @Dependency private(set) var commands: Commands
    @Parameter(title: .init("Action", bundle: .module)) var action: ActionEntity
    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$action)") }

    var request: Commands.Request { .run(.actions, action.id) }
}

struct RunMacroIntent: CommandIntent {
    static let title: LocalizedStringResource = .init("Run Macro", bundle: .module)
    static let description: IntentDescription? = IntentDescription(.init("Starts a saved macro in the current configuration.", bundle: .module))
    @Dependency private(set) var commands: Commands
    @Parameter(title: .init("Macro", bundle: .module)) var macro: MacroEntity
    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$macro)") }

    var request: Commands.Request { .run(.macros, macro.id) }
}

struct SelectConfigurationIntent: CommandIntent {
    static let title: LocalizedStringResource = .init("Select Configuration", bundle: .module)
    static let description: IntentDescription? = IntentDescription(.init("Switches to a saved set of devices, bindings and macros.", bundle: .module))
    @Dependency private(set) var commands: Commands
    @Parameter(title: .init("Configuration", bundle: .module)) var configuration: ConfigurationEntity
    static var parameterSummary: some ParameterSummary { Summary("Select \(\.$configuration)") }

    var request: Commands.Request { .run(.configurations, configuration.id) }
}

struct SetVariableIntent: CommandIntent {
    static let title: LocalizedStringResource = .init("Set Variable", bundle: .module)
    static let description: IntentDescription? = IntentDescription(.init("Changes an integer value used by binding conditions.", bundle: .module))
    @Dependency private(set) var commands: Commands
    @Parameter(title: .init("Variable", bundle: .module)) var variable: String
    @Parameter(title: .init("Value", bundle: .module)) var value: Int

    static var parameterSummary: some ParameterSummary { Summary("Set \(\.$variable) to \(\.$value)") }

    var request: Commands.Request { .variable(variable, value) }
}

public struct SetConnectionIntent: CommandIntent {
    public static let title: LocalizedStringResource = .init("Set Device Connection", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(.init("Connects or disconnects a paired Bluetooth device that supports the change.", bundle: .module))
    @Dependency public private(set) var commands: Commands
    @Parameter(title: .init("Device", bundle: .module)) public var device: DeviceEntity
    @Parameter(title: .init("Connect", bundle: .module)) public var connect: Bool

    public init() {}
    public init(_ device: Snapshot.Device, connect: Bool) {
        self.device = DeviceEntity(device)
        self.connect = connect
    }

    public var request: Commands.Request { .connection(device: device.id, connect: connect) }
}

public struct SetDeviceControlIntent: CommandIntent {
    public static let title: LocalizedStringResource = .init("Change Device Setting", bundle: .module)
    public static let isDiscoverable = false
    @Dependency public private(set) var commands: Commands
    @Parameter(title: .init("Selection", bundle: .module)) private var selection: ControlChoice

    public init() {}
    public init(_ device: Snapshot.Device, choice: Snapshot.Device.Control.Choice) { selection = ControlChoice(device: device.id, choice: choice) }

    public var request: Commands.Request { .control(device: selection.device, selection: selection.choice.id) }
}

public struct PlaybackIntent: AudioPlaybackIntent, CommandIntent {
    public static let title: LocalizedStringResource = .init("Control Playback", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(.init("Plays or pauses the current track.", bundle: .module))
    @Dependency public private(set) var commands: Commands
    @Parameter(title: .init("Play", bundle: .module)) public var play: Bool
    @Parameter(title: .init("Player", bundle: .module)) private var application: String?
    @Parameter(title: .init("Track Identifier", bundle: .module)) private var trackIdentifier: String?

    public init() {}
    public init(_ track: Snapshot.Track) {
        play = !track.isPlaying
        application = track.application
        trackIdentifier = track.identifier
    }

    public var request: Commands.Request { .playback(play ? .resume : .pause, application: application, trackIdentifier: trackIdentifier) }
}

public struct SkipPlaybackIntent: AudioPlaybackIntent, CommandIntent {
    public static let title: LocalizedStringResource = .init("Skip Within Track", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(.init("Skips forward or backward by the interval set in Visual Indicators.", bundle: .module))
    @Dependency public private(set) var commands: Commands
    @Parameter(title: .init("Forward", bundle: .module)) public var forward: Bool
    @Parameter(title: .init("Player", bundle: .module)) private var application: String?
    @Parameter(title: .init("Track Identifier", bundle: .module)) private var trackIdentifier: String?

    public init() {}
    public init(_ track: Snapshot.Track, forward: Bool) {
        self.forward = forward
        application = track.application
        trackIdentifier = track.identifier
    }

    public var request: Commands.Request {
        get throws {
            let track = try CancellationError.require(Snapshot.read()?.track, or: CancellationError())
            let seconds = track.skip.rawValue
            return .playback(.skip(by: .seconds(forward ? seconds : -seconds)), application: application ?? track.application, trackIdentifier: trackIdentifier ?? track.identifier)
        }
    }
}

public struct IndicatorFilter: SetFocusFilterIntent {
    public static let title: LocalizedStringResource = .init("Silence Indicators and Alerts", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(.init("Chooses which displays and alerts to silence while this Focus is on.", bundle: .module))
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    @Dependency private var commands: Commands
    @Parameter(title: .init("Silence Indicators", bundle: .module), default: true) public var silencesIndicators: Bool
    @Parameter(title: .init("Silence Alerts", bundle: .module), default: true) public var silencesAlerts: Bool

    public init() {}

    public var displayRepresentation: DisplayRepresentation {
        switch (silencesIndicators, silencesAlerts) {
        case (true, true): DisplayRepresentation(title: .init("Silence indicators and alerts", bundle: .module))
        case (true, false): DisplayRepresentation(title: .init("Silence indicators", bundle: .module))
        case (false, true): DisplayRepresentation(title: .init("Silence alerts", bundle: .module))
        case (false, false): DisplayRepresentation(title: .init("Allow indicators and alerts", bundle: .module))
        }
    }

    public func perform() async throws(any Error) -> some IntentResult {
        let active: Self? =
            switch await Result(catching: { try await Self.current }) {
            case .success(let filter): filter
            case .failure(let error as SetFocusFilterIntentError) where error == .notFound: nil
            case .failure(let error): throw error
            }
        try await commands.perform(.focus(silencesIndicators: active?.silencesIndicators == true, silencesAlerts: active?.silencesAlerts == true))
        return .result()
    }
}

public struct Shortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ShowPanelIntent(), phrases: ["Show \(.applicationName)"], shortTitle: .init("Show Panel", bundle: .module), systemImageName: Snapshot.appSymbol)
        AppShortcut(
            intent: RunMacroIntent(), phrases: ["Run \(\.$macro) in \(.applicationName)", "Run a macro in \(.applicationName)"], shortTitle: .init("Run Macro", bundle: .module),
            systemImageName: "play.rectangle")
    }
}
