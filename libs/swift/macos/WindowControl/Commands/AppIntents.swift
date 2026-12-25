public import AppIntents
internal import CoreGraphics
internal import Desktop
public import Foundation
internal import MemberwiseInit
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WindowCommandEntity: AppEntity, Hashable, Sendable {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Window Command")
    public static let defaultQuery = WindowCommandEntityQuery()

    public static let catalog: [Self] =
        PlacementPreset.catalog.map { entry in Self(id: entry.id, title: entry.title, command: entry.preset.command) } + [
            Self(id: "stash-left", title: "Stash Left", command: .stash(edge: .left)), Self(id: "stash-right", title: "Stash Right", command: .stash(edge: .right)),
            Self(id: "unstash-left", title: "Unstash Left", command: .unstash(edge: .left)), Self(id: "unstash-right", title: "Unstash Right", command: .unstash(edge: .right)),
            Self(id: "tile-promote", title: "Promote Tiled Window", command: .tilePromote), Self(id: "tile-toggle-float", title: "Toggle Float", command: .tileToggleFloat),
            Self(id: "tile-balance", title: "Balance Tiled Windows", command: .tileBalance), Self(id: "tile-flatten", title: "Flatten Tiles", command: .tileFlatten),
            Self(id: "tile-all", title: "Tile All Windows", command: .tileAll(columns: nil)), Self(id: "cascade-all", title: "Cascade All Windows", command: .cascadeAll),
            Self(id: "strip-center", title: "Center Strip Column", command: .stripCenter), Self(id: "strip-toggle-tabbed", title: "Toggle Tabbed Strip", command: .stripToggleTabbed),
            Self(id: "strip-expel", title: "Expel from Strip", command: .stripExpel), Self(id: "undo", title: "Undo Window Move", command: .undo),
            Self(id: "initial", title: "Restore Initial Frame", command: .initial), Self(id: "edit-zones", title: "Edit Zones", command: .editZones),
            Self(id: "switcher-open", title: "Open Window Switcher", command: .switcherOpen(slot: 1))
        ]

    public let id: String
    public let title: String
    public let command: WindowCommand

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

public struct WindowCommandEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public init() {}

    public func entities(for identifiers: [WindowCommandEntity.ID]) -> [WindowCommandEntity] { WindowCommandEntity.catalog.filter { [wanted = Set(identifiers)] entity in wanted.contains(entity.id) } }

    public func entities(matching text: String) -> [WindowCommandEntity] {
        WindowCommandEntity.catalog.filter { entity in entity.title.localizedStandardContains(text) || entity.id.localizedStandardContains(text) }
    }

    public func allEntities() -> [WindowCommandEntity] { WindowCommandEntity.catalog }
}

public struct WindowEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Window")
    public static let defaultQuery = WindowEntityQuery()

    public let id: Int
    @Property(title: "Title") public var title: String
    @Property(title: "App") public var app: String
    @Property(title: "Minimized") public var isMinimized: Bool
    @Property(title: "Hidden") public var isHidden: Bool
    @Property(title: "Full Screen") public var isFullscreen: Bool

    public init(_ window: WindowSnapshot) {
        id = Int(window.id.rawValue)
        (title, app, isMinimized, isHidden, isFullscreen) = (window.title, window.appName, window.isMinimized, window.isHidden, window.isFullscreen)
    }

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)", subtitle: "\(app)") }

    fileprivate var target: WindowTarget { .window(id: WindowSnapshot.ID(rawValue: CGWindowID(truncatingIfNeeded: id))) }
}

public struct WindowEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Dependency private var controller: WindowController

    public init() {}

    public func entities(for identifiers: [WindowEntity.ID]) async -> [WindowEntity] { await allEntities().filter { [wanted = Set(identifiers)] window in wanted.contains(window.id) } }

    public func entities(matching text: String) async -> [WindowEntity] {
        await allEntities().filter { window in window.title.localizedStandardContains(text) || window.app.localizedStandardContains(text) }
    }

    public func allEntities() async -> [WindowEntity] { await controller.snapshot.windows.map { window in WindowEntity(window) } }
}

public struct WorkspaceLayoutEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Workspace Layout")
    public static let defaultQuery = WorkspaceLayoutEntityQuery()

    public let id: UUID
    @Property(title: "Name") public var name: String
    @Property(title: "Windows") public var windowCount: Int

    public init(_ layout: WorkspaceLayoutSnapshot) {
        id = layout.id.rawValue
        (name, windowCount) = (layout.name, layout.apps.count)
    }

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", subtitle: "\(windowCount) windows") }
}

public struct WorkspaceLayoutEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Dependency private var controller: WindowController

    public init() {}

    public func entities(for identifiers: [WorkspaceLayoutEntity.ID]) async -> [WorkspaceLayoutEntity] {
        await allEntities().filter { [wanted = Set(identifiers)] layout in wanted.contains(layout.id) }
    }

    public func entities(matching text: String) async -> [WorkspaceLayoutEntity] { await allEntities().filter { layout in layout.name.localizedStandardContains(text) } }

    public func allEntities() async -> [WorkspaceLayoutEntity] { await controller.snapshot.workspaceLayouts.map { layout in WorkspaceLayoutEntity(layout) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WindowControlIntentsPackage: AppIntentsPackage, Sendable {}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public struct PlaceWindowIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Place Window"
    public static let description = IntentDescription("Applies a window placement, tiling, or layout command.")
    public static var parameterSummary: some ParameterSummary { Summary("Apply \(\.$command) to \(\.$window)") }

    @Parameter(title: "Command", description: "What happens to the window.") public var command: WindowCommandEntity
    @Parameter(title: "Window", description: "The window to place, or none for the window in use.") public var window: WindowEntity?
    @Dependency private var controller: WindowController

    public init() {}

    public init(command: WindowCommandEntity, window: WindowEntity? = nil) { (self.command, self.window) = (command, window) }

    public func perform() async throws(WindowControlError) -> some IntentResult & ReturnsValue<WindowEntity?> {
        let placed = try await controller.execute(command.command, target: window?.target ?? .focused).resolvedWindowID
        return .result(value: await controller.snapshot.windows.first { window in window.id == placed }.map { window in WindowEntity(window) })
    }
}

public struct ApplyWorkspaceLayoutIntent: ProgressReportingIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Apply Workspace Layout"
    public static let description = IntentDescription("Arranges windows and launches apps for a saved workspace layout, and ends once its windows stand.")
    public static var parameterSummary: some ParameterSummary { Summary("Arrange windows as \(\.$layout)") }

    @Parameter(title: "Layout", description: "The saved arrangement of windows.") public var layout: WorkspaceLayoutEntity
    @Dependency private var controller: WindowController

    public init() {}

    public init(layout: WorkspaceLayoutEntity) { self.layout = layout }

    public func perform() async throws(WindowControlError) -> some IntentResult {
        try await controller.applyWorkspaceLayout(.init(rawValue: layout.id)) { [progress] placement in
            (progress.totalUnitCount, progress.completedUnitCount) = (Int64(placement.total), Int64(placement.placed + placement.failed))
        }
        return .result()
    }
}

public struct CaptureWorkspaceLayoutIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Capture Workspace Layout"
    public static let description = IntentDescription("Saves the current arrangement of the desktop or opens a review before saving.")
    public static var parameterSummary: some ParameterSummary { Summary("Save the desktop as \(\.$layoutName)") { \.$review } }

    @Parameter(title: "Layout Name", description: "The name the layout is saved under.") public var layoutName: String
    @Parameter(title: "Review before Saving", description: "Choose the windows to keep before the layout is saved.", default: false) public var review: Bool
    @Dependency private var controller: WindowController

    public init() {}

    public func perform() async throws(WindowControlError) -> some IntentResult & ReturnsValue<WorkspaceLayoutEntity?> {
        let id = WorkspaceLayoutSnapshot.ID(UUID())
        _ = try await controller.execute(.workspace(action: review ? .editCapture(name: layoutName, id: id) : .capture(name: layoutName, id: id)))
        return .result(value: await controller.snapshot.workspaceLayouts.first { layout in layout.id == id }.map { layout in WorkspaceLayoutEntity(layout) })
    }
}

public struct SwitchWorkspaceIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Switch Virtual Workspace"
    public static let description = IntentDescription("Switches the active virtual workspace slot.")
    public static var parameterSummary: some ParameterSummary { Summary("Switch to workspace \(\.$workspaceSlot)") }

    @Parameter(title: "Workspace", description: "The number of the workspace, from 1.", controlStyle: .stepper, inclusiveRange: (1, 99)) public var workspaceSlot: Int
    @Dependency private var controller: WindowController

    public init() {}

    public init(workspaceSlot: Int) { self.workspaceSlot = workspaceSlot }

    public func perform() async throws(WindowControlError) -> some IntentResult {
        _ = try await controller.execute(.workspace(action: .switchTo(slot: .init(rawValue: workspaceSlot))))
        return .result()
    }
}

public struct WorkspaceFocusFilter: SetFocusFilterIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let title: LocalizedStringResource = "Set Window Layout"
    public static let description = IntentDescription("Arranges windows as a saved layout when a Focus begins.")

    @Parameter(title: "Layout", description: "The layout to arrange when the Focus begins.") public var layout: WorkspaceLayoutEntity?
    @Dependency private var controller: WindowController

    public init() {}

    public var displayRepresentation: DisplayRepresentation { layout?.displayRepresentation ?? "No layout" }

    public func perform() async throws(WindowControlError) -> some IntentResult {
        switch layout {
        case let layout?: try await controller.applyWorkspaceLayout(.init(rawValue: layout.id))
        case nil: ()
        }
        return .result()
    }
}
