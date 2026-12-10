public import AppIntents
internal import CoreGraphics
internal import Foundation
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowCommandEntity: AppEntity, Hashable, Sendable {
    // --- [CONSTANTS]

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Window Command")
    public static let defaultQuery = WindowCommandEntityQuery()

    private static let regionEntries: [(id: String, title: String, rect: CGRect)] = [
        ("left-half", "Left Half", WindowPlacement.leftHalf),
        ("right-half", "Right Half", WindowPlacement.rightHalf),
        ("top-half", "Top Half", WindowPlacement.topHalf),
        ("bottom-half", "Bottom Half", WindowPlacement.bottomHalf),
        ("top-left", "Top Left Quarter", WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 0)),
        ("top-right", "Top Right Quarter", WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 0)),
        ("bottom-left", "Bottom Left Quarter", WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 1)),
        ("bottom-right", "Bottom Right Quarter", WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 1)),
        ("maximize", "Maximize", WindowPlacement.maximize),
        ("almost-maximize", "Almost Maximize", WindowPlacement.almostMaximize),
        ("left-third", "Left Third", WindowPlacement.leftThird),
        ("center-third", "Center Third", WindowPlacement.centerThird),
        ("right-third", "Right Third", WindowPlacement.rightThird),
        ("left-two-thirds", "Left Two Thirds", WindowPlacement.leftTwoThirds),
        ("right-two-thirds", "Right Two Thirds", WindowPlacement.rightTwoThirds),
    ]

    private static let directEntries: [Self] = [
        Self(id: "center", title: "Center", command: .place(action: .center(mode: .geometric))),
        Self(id: "macos-center", title: "macOS Center", command: .place(action: .center(mode: .macOS))),
        Self(id: "reasonable-size", title: "Reasonable Size", command: .place(action: .reasonableSize)),
        Self(id: "fill", title: "Fill Empty Space", command: .place(action: .fill(avoiding: []))),
        Self(id: "stash-left", title: "Stash Left", command: .stash(edge: .minX)),
        Self(id: "stash-right", title: "Stash Right", command: .stash(edge: .maxX)),
        Self(id: "unstash-left", title: "Unstash Left", command: .unstash(edge: .minX)),
        Self(id: "unstash-right", title: "Unstash Right", command: .unstash(edge: .maxX)),
        Self(id: "tile-balance", title: "Balance Tiled Windows", command: .tileBalance),
        Self(id: "tile-toggle-float", title: "Toggle Float", command: .tileToggleFloat),
        Self(id: "strip-center", title: "Center Strip Column", command: .stripCenter),
        Self(id: "undo", title: "Undo Window Move", command: .undo),
        Self(id: "initial", title: "Restore Initial Frame", command: .initial),
    ]

    public static let catalog: [Self] =
        regionEntries.map { entry in Self(id: entry.id, title: entry.title, command: .place(action: .region(rect: entry.rect))) }
        + directEntries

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
            windowID.flatMap(CGWindowID.init(exactly:)).map(WindowTarget.window(id:)) ?? .focused
        _ = try await controller.execute(command.command, target: target)
        return .result()
    }
}

public struct ApplyWorkspaceLayoutIntent: AppIntent {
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
