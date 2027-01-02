public import AppIntents
public import Foundation
public import IdentifiedCollections
internal import Search
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowCommandEntity: AppEntity, Hashable, Sendable {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("Window Command", bundle: .module))
    public static let defaultQuery = WindowCommandEntityQuery()
    public static let catalog = IdentifiedArray(uniqueElements: WindowCommand.catalog.compactMap(\.entity), id: \.id)

    public let id: String
    public let command: WindowCommand

    public var title: String { String(localized: command.descriptor.title) }

    public var displayRepresentation: DisplayRepresentation {
        let descriptor = command.descriptor
        return DisplayRepresentation(title: descriptor.title, image: .init(systemName: descriptor.symbol))
    }
}

public struct WindowCommandEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public init() {}

    public func entities(for identifiers: [WindowCommandEntity.ID]) -> [WindowCommandEntity] { identifiers.compactMap { WindowCommandEntity.catalog[id: $0] } }

    public func entities(matching text: String) -> [WindowCommandEntity] { allEntities().matching(text) { SearchableCandidate(title: $0.title, keywords: [$0.id]) } }

    public func allEntities() -> [WindowCommandEntity] { WindowCommandEntity.catalog.elements }
}

public struct WindowEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("Window", bundle: .module))
    public static let defaultQuery = WindowEntityQuery()

    public let id: UUID
    @Property(title: .init("Title", bundle: .module)) public var title: String
    @Property(title: .init("App", bundle: .module)) public var app: String
    @Property(title: .init("Minimized", bundle: .module)) public var isMinimized: Bool
    @Property(title: .init("Hidden", bundle: .module)) public var isHidden: Bool
    @Property(title: .init("Full Screen", bundle: .module)) public var isFullscreen: Bool

    public init?(_ window: WindowSnapshot) {
        switch window.instance {
        case let instance?:
            id = instance
            (title, app, isMinimized, isHidden, isFullscreen) = (window.title, window.appName, window.isMinimized, window.isHidden, window.isFullscreen)
        case nil: return nil
        }
    }

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: .init("\(title)", bundle: .module), subtitle: .init("\(app)", bundle: .module)) }
}

public struct WindowEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Dependency private var controller: WindowController

    public init() {}

    public func entities(for identifiers: [WindowEntity.ID]) async -> [WindowEntity] { await controller.snapshot.windows.identified(by: identifiers, using: \.instance).compactMap(WindowEntity.init) }

    public func entities(matching text: String) async -> [WindowEntity] {
        await controller.snapshot.windows.matching(text) { SearchableCandidate(title: $0.title, subtitle: $0.appName) }.compactMap(WindowEntity.init)
    }

    public func allEntities() async -> [WindowEntity] { await controller.snapshot.windows.compactMap(WindowEntity.init) }
}

public struct WorkspaceLayoutEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: .init("Workspace Layout", bundle: .module))
    public static let defaultQuery = WorkspaceLayoutEntityQuery()

    public let id: UUID
    @Property(title: .init("Name", bundle: .module)) public var name: String
    @Property(title: .init("Windows", bundle: .module)) public var windowCount: Int

    public init(_ layout: WorkspaceLayoutSnapshot) {
        id = layout.id.rawValue
        (name, windowCount) = (layout.name, layout.apps.count)
    }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: .init("\(name)", bundle: .module), subtitle: LocalizedStringResource("^[\(windowCount) window](inflect: true)", bundle: .module))
    }

    fileprivate func apply(using controller: WindowController, onProgress: @Sendable (WorkspacePlacementProgress) -> Void = { _ in }) async throws(WindowControlError) {
        try await controller.applyWorkspaceLayout(.init(rawValue: id), onProgress: onProgress)
    }
}

public struct WorkspaceLayoutEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Dependency private var controller: WindowController

    public init() {}

    public func entities(for identifiers: [WorkspaceLayoutEntity.ID]) async -> [WorkspaceLayoutEntity] {
        await controller.snapshot.workspaceLayouts.identified(by: identifiers) { $0.id.rawValue }.map(WorkspaceLayoutEntity.init)
    }

    public func entities(matching text: String) async -> [WorkspaceLayoutEntity] {
        await controller.snapshot.workspaceLayouts.matching(text) { SearchableCandidate(title: $0.name) }.map(WorkspaceLayoutEntity.init)
    }

    public func allEntities() async -> [WorkspaceLayoutEntity] { await controller.snapshot.workspaceLayouts.map(WorkspaceLayoutEntity.init) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    fileprivate func identified<ID: Hashable>(by identifiers: [ID], using identifier: (Element) -> ID?) -> Self {
        filter { [wanted = Set(identifiers)] in identifier($0).map(wanted.contains) == true }
    }

    fileprivate func matching(_ text: String, by candidate: (Element) -> SearchableCandidate?) -> Self {
        SearchMatcher(text, matching: .words, folding: .localizedSearch).ranked(self, candidate: candidate)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WindowControlIntentsPackage: AppIntentsPackage, Sendable {}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public struct PlaceWindowIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title = LocalizedStringResource("Place Window", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(.init("Places, tiles, moves, or closes a window.", bundle: .module))

    public static var parameterSummary: some ParameterSummary { Summary("Apply \(\.$command) to \(\.$window)") }

    @Parameter(title: .init("Command", bundle: .module), description: .init("What happens to the window.", bundle: .module)) public var command: WindowCommandEntity
    @Parameter(title: .init("Window", bundle: .module), description: .init("The window to place, or none for the window in use.", bundle: .module)) public var window: WindowEntity?
    @Dependency private var controller: WindowController

    public init() {}
    public init(command: WindowCommandEntity, window: WindowEntity? = nil) { (self.command, self.window) = (command, window) }

    public func perform() async throws(WindowControlError) -> some IntentResult & ReturnsValue<WindowEntity?> {
        let placed = try await controller.execute(command.command, on: window.map { .instance(id: $0.id) } ?? .focused).windows.first
        return .result(value: placed.flatMap(WindowEntity.init))
    }
}

public struct ApplyWorkspaceLayoutIntent: ProgressReportingIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title = LocalizedStringResource("Apply Workspace Layout", bundle: .module)

    public static let description: IntentDescription? = IntentDescription(
        .init("Arranges windows and launches apps for a saved layout. Some windows may fail or time out. Applying another layout ends the wait.", bundle: .module))

    public static var parameterSummary: some ParameterSummary { Summary("Arrange windows as \(\.$layout)") }

    @Parameter(title: .init("Layout", bundle: .module), description: .init("The saved arrangement of windows.", bundle: .module)) public var layout: WorkspaceLayoutEntity
    @Dependency private var controller: WindowController

    public init() {}
    public init(layout: WorkspaceLayoutEntity) { self.layout = layout }

    public func perform() async throws(WindowControlError) -> some IntentResult {
        try await layout.apply(using: controller) { [progress] placement in
            (progress.totalUnitCount, progress.completedUnitCount) = (Int64(placement.total), Int64(placement.placed + placement.failed))
        }
        return .result()
    }
}

public struct CaptureWorkspaceLayoutIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title = LocalizedStringResource("Capture Workspace Layout", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(
        .init("Saves the desktop arrangement or opens it for review. Review can continue after this action finishes.", bundle: .module))

    public static var parameterSummary: some ParameterSummary { Summary("Save the desktop as \(\.$layoutName)") { \.$review } }

    @Parameter(title: .init("Layout Name", bundle: .module), description: .init("The name the layout is saved under.", bundle: .module)) public var layoutName: String
    @Parameter(title: .init("Review before Saving", bundle: .module), description: .init("Choose the windows to keep before the layout is saved.", bundle: .module), default: false) public var review:
        Bool
    @Dependency private var controller: WindowController

    public init() {}

    public func perform() async throws(WindowControlError) -> some IntentResult & ReturnsValue<WorkspaceLayoutEntity?> {
        let id = WorkspaceLayoutSnapshot.ID(UUID())
        try await controller.execute(.workspace(.capture(named: layoutName, reviewing: review, id: id)))
        return .result(value: await controller.snapshot.workspaceLayouts.first { layout in layout.id == id }.map(WorkspaceLayoutEntity.init))
    }
}

public struct SwitchWorkspaceIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title = LocalizedStringResource("Switch Virtual Workspace", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(.init("Switches the active virtual workspace slot.", bundle: .module))

    public static var parameterSummary: some ParameterSummary { Summary("Switch to workspace \(\.$workspaceSlot)") }

    @Parameter(title: .init("Workspace", bundle: .module), description: .init("The number of the workspace, from 1.", bundle: .module)) public var workspaceSlot: Int
    @Dependency private var controller: WindowController

    public init() {}
    public init(workspaceSlot: Int) { self.workspaceSlot = workspaceSlot }

    public func perform() async throws(WindowControlError) -> some IntentResult {
        try await controller.execute(.workspace(.switchTo(slot: .init(rawValue: workspaceSlot))))
        return .result()
    }
}

public struct WorkspaceFocusFilter: SetFocusFilterIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let title = LocalizedStringResource("Set Window Layout", bundle: .module)
    public static let description: IntentDescription? = IntentDescription(.init("Arranges windows as a saved layout when a Focus begins.", bundle: .module))

    @Parameter(title: .init("Layout", bundle: .module), description: .init("The layout to arrange when the Focus begins.", bundle: .module)) public var layout: WorkspaceLayoutEntity?
    @Dependency private var controller: WindowController

    public init() {}

    public var displayRepresentation: DisplayRepresentation { layout?.displayRepresentation ?? DisplayRepresentation(title: LocalizedStringResource("No layout", bundle: .module)) }

    public func perform() async throws(WindowControlError) -> some IntentResult {
        try await layout?.apply(using: controller)
        return .result()
    }
}
