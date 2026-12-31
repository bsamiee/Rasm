public import AppIntents
public import Foundation
internal import Search
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct CommandEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Command")
    public static let defaultQuery = CommandEntityQuery()

    public let id: String
    public let title: LocalizedStringResource
    public let subtitle: LocalizedStringResource?
    public let systemImage: String?

    public init(_ command: Command) { (id, title, subtitle, systemImage) = (command.id.rawValue, command.title, command.subtitle, command.systemImage) }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: title, subtitle: subtitle, image: systemImage.map { symbol in DisplayRepresentation.Image(systemName: symbol) })
    }
}

public struct CommandEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main

    public init() {}

    public func entities(for identifiers: [String]) async -> [CommandEntity] {
        let wanted = Set(identifiers)
        return await CommandCenter.front.filter { wanted.contains($0.id.rawValue) }.map(CommandEntity.init)
    }

    public func entities(matching text: String) async -> [CommandEntity] {
        let offered = await CommandCenter.front
        let locale = Locale.current
        return SearchMatcher(text, locale: locale).ranked(offered) { command in command.candidate(in: locale) }.map(CommandEntity.init)
    }

    public func allEntities() async -> [CommandEntity] { await CommandCenter.front.map(CommandEntity.init) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct InterfaceIntentsPackage: AppIntentsPackage, Sendable {}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public struct RunCommandIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = .foreground
    public static let title: LocalizedStringResource = "Run Command"
    public static let description: IntentDescription? = IntentDescription("Runs a command of the front window, and ends once the command has.")

    @Parameter(title: "Command", description: "The command to run.") public var command: CommandEntity

    public init() {}
    public init(_ command: CommandEntity) { self.command = command }

    public static var parameterSummary: some ParameterSummary { Summary("Run \(\.$command)") }

    @MainActor public func perform() async throws(any Error) -> some IntentResult {
        let id = Command.ID(rawValue: command.id)
        let ran = try await CommandCenter.front.first { $0.id == id }?.perform()
        let outcome: Result<Void, InterfaceError> = ran == true ? .success(()) : .failure(.unavailableCommand(id))
        try outcome.get()
        return .result()
    }
}
