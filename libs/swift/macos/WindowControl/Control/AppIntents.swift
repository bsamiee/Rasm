public import AppIntents
internal import CoreGraphics
internal import Errors
internal import Foundation
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowCommandEntity: AppEntity, Hashable, Sendable {
    // --- [CONSTANTS]

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Window Command")
    public static let defaultQuery = WindowCommandEntityQuery()

    public static let catalog: [Self] = WindowCommand.catalog.map { entry in
        Self(id: entry.id, title: entry.title, command: entry.command)
    }

    // --- [PROPERTIES]

    public let id: String
    public let title: String
    public let command: WindowCommand

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }

    // --- [INITIALIZATION]

    public init(id: String, title: String, command: WindowCommand) {
        self.id = id
        self.title = title
        self.command = command
    }
}

public struct WindowCommandEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public init() {}

    public func entities(for identifiers: [WindowCommandEntity.ID]) -> [WindowCommandEntity] {
        let allowed = Set(identifiers)
        return WindowCommandEntity.catalog.filter { entity in allowed.contains(entity.id) }
    }

    public func entities(matching string: String) -> [WindowCommandEntity] {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            ? WindowCommandEntity.catalog
            : WindowCommandEntity.catalog.filter { entity in
                entity.title.localizedCaseInsensitiveContains(trimmed)
                    || entity.id.localizedCaseInsensitiveContains(trimmed)
            }
    }

    public func allEntities() -> [WindowCommandEntity] {
        WindowCommandEntity.catalog
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WindowControlIntentsPackage: AppIntentsPackage, Sendable {}

public struct PlaceWindowIntent: AppIntent {
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Place Window"
    public static let description = IntentDescription("Applies a window placement, tiling, or layout command.")

    @Parameter(title: "Command")
    public var command: WindowCommandEntity

    @Parameter(title: "Window ID")
    public var windowID: Int?

    @Dependency
    private var controller: WindowController

    public init() {}

    public init(command: WindowCommandEntity, windowID: Int? = nil) {
        self.command = command
        self.windowID = windowID
    }

    public func perform() async throws -> some IntentResult {
        let target: WindowTarget =
            switch windowID {
                case nil: .focused
                case let identifier?:
                    switch CGWindowID(exactly: identifier) {
                        case let id?: .window(id: id)
                        case nil:
                            throw DomainError<ControlReason>(subject: "window target", reason: .unknownTarget("window:\(identifier)"))
                    }
            }
        _ = try await controller.execute(command.command, target: target)
        return .result()
    }
}

public struct ApplyWorkspaceLayoutIntent: AppIntent {
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Apply Workspace Layout"
    public static let description = IntentDescription("Arranges windows and launches apps for a saved workspace layout.")

    @Parameter(title: "Layout Name")
    public var layoutName: String

    @Dependency
    private var controller: WindowController

    public init() {}

    public init(layoutName: String) {
        self.layoutName = layoutName
    }

    public func perform() async throws -> some IntentResult {
        _ = try await controller.applyWorkspaceLayout(named: layoutName)
        return .result()
    }
}

public struct SwitchWorkspaceIntent: AppIntent {
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Switch Virtual Workspace"
    public static let description = IntentDescription("Switches the active virtual workspace slot.")

    @Parameter(title: "Workspace Slot")
    public var workspaceSlot: Int

    @Dependency
    private var controller: WindowController

    public init() {}

    public init(workspaceSlot: Int) {
        self.workspaceSlot = workspaceSlot
    }

    public func perform() async throws -> some IntentResult {
        _ = await controller.dispatch(.virtualWorkspaceSwitch(slot: workspaceSlot))
        return .result()
    }
}
