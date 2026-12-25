public import AppIntents
public import Foundation
internal import Search

// --- [TYPES] ---------------------------------------------------------------------------

public struct CommandEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Command")
    public static let defaultQuery = CommandEntityQuery()

    public let id: CommandID
    public let title: LocalizedStringResource
    public let subtitle: LocalizedStringResource?
    public let systemImage: String?

    public init(_ command: Command) { (id, title, subtitle, systemImage) = (command.id, command.title, command.subtitle, command.systemImage) }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: title, subtitle: subtitle, image: systemImage.map { symbol in DisplayRepresentation.Image(systemName: symbol) })
    }
}

public struct CommandEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main

    public init() {}

    public func entities(for identifiers: [CommandID]) async -> [CommandEntity] { await allEntities().filter { [wanted = Set(identifiers)] command in wanted.contains(command.id) } }

    public func entities(matching text: String) async -> [CommandEntity] {
        let offered = await CommandCenter.front
        return SearchMatcher(text).ranked(offered) { command in command.candidate(in: .current) }.map { command in CommandEntity(command) }
    }

    public func allEntities() async -> [CommandEntity] { await CommandCenter.front.map { command in CommandEntity(command) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct InterfaceIntentsPackage: AppIntentsPackage, Sendable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CommandID: EntityIdentifierConvertible {
    public var entityIdentifierString: String { rawValue }

    public static func entityIdentifier(for text: String) -> Self? { Self(rawValue: text) }
}

extension CommandCenter {
    fileprivate static func performInFront(_ id: CommandID) async throws(any Error) {
        switch try await front.first(where: { offered in offered.id == id })?.perform() {
        case true?: ()
        case false?, nil: throw InterfaceError.unavailableCommand(id)
        }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public struct RunCommandIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = .foreground
    public static let title: LocalizedStringResource = "Run Command"
    public static let description = IntentDescription("Runs a command of the front window, and ends once the command has.")
    public static var parameterSummary: some ParameterSummary { Summary("Run \(\.$command)") }

    @Parameter(title: "Command", description: "The command to run.") public var command: CommandEntity

    public init() {}

    public init(_ command: CommandEntity) { self.command = command }

    @MainActor public func perform() async throws(any Error) -> some IntentResult {
        try await CommandCenter.performInFront(command.id)
        return .result()
    }
}
