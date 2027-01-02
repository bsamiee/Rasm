public import AppIntents
public import Foundation
internal import Search
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct CommandEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("Command", bundle: .module))
    public static let defaultQuery = CommandEntityQuery()

    public let id: String
    public let displayRepresentation: DisplayRepresentation

    public init(_ command: Command) {
        id = command.id.rawValue
        let image: DisplayRepresentation.Image? = command.icon.flatMap { icon in
            switch (icon, icon.placeholder) {
            case (.file(let url, .preview, _), _): .init(url: url)
            case (.file, .symbol(let symbol)), (.artwork, .symbol(let symbol)), (.contentType, .symbol(let symbol)): .init(systemName: symbol.name)
            case (.file, .image), (.artwork, .image), (.contentType, .image): nil
            }
        }
        displayRepresentation = DisplayRepresentation(title: command.title, subtitle: command.subtitle, image: image)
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
    public static let title: LocalizedStringResource = .init("Run Command", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(.init("Runs a command of the front window, and ends once the command has.", bundle: .module))

    @Parameter(title: .init("Command", bundle: .module), description: .init("The command to run.", bundle: .module)) public var command: CommandEntity

    public init() {}
    public init(_ command: CommandEntity) { self.command = command }

    public static var parameterSummary: some ParameterSummary { Summary("Run \(\.$command)") }

    @MainActor public func perform() async throws(any Error) -> some IntentResult {
        let id = Command.ID(rawValue: command.id)
        let performed = try await CommandCenter.front.first(where: { $0.id == id })?.perform()
        let outcome: Result<Void, InterfaceError> = performed == true ? .success(()) : .failure(.unavailableCommand(id))
        try outcome.get()
        return .result()
    }
}
