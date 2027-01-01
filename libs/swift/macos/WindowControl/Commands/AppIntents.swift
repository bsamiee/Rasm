public import AppIntents
internal import Desktop
public import Foundation
internal import MemberwiseInit
internal import Search
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WindowCommandEntity: AppEntity, Hashable, Sendable {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Window Command")
    public static let defaultQuery = WindowCommandEntityQuery()

    public static let catalog: [Self] =
        PlacementPreset.catalog.map { entry in Self(id: entry.id, title: entry.title, command: entry.preset.command) } + [
            Self(id: "stash-left", title: String(localized: "Stash Left", bundle: .module), command: .stash(edge: .left)),
            Self(id: "stash-right", title: String(localized: "Stash Right", bundle: .module), command: .stash(edge: .right)),
            Self(id: "unstash-left", title: String(localized: "Unstash Left", bundle: .module), command: .unstash(edge: .left)),
            Self(id: "unstash-right", title: String(localized: "Unstash Right", bundle: .module), command: .unstash(edge: .right))
        ]
        + [
            ("tile-promote", .tile(.promote)), ("tile-toggle-float", .tile(.toggleFloating)), ("tile-balance", .tile(.balance)), ("tile-flatten", .tile(.flatten)), ("tile-all", .arrange(.tile())),
            ("cascade-all", .arrange(.cascade)), ("reverse-all", .arrange(.reverse)), ("strip-center", .strip(.centerColumn)), ("strip-toggle-tabbed", .strip(.toggleTabbed)),
            ("strip-expel", .strip(.expel)), ("undo", .place(.undo)), ("initial", .place(.initial)), ("edit-zones", .zones(.edit())), ("switcher-open", .switcher(.open()))
        ].map { (id: String, command: WindowCommand) in Self(id: id, title: String(localized: command.title), command: command) }

    public let id: String
    public let title: String
    public let command: WindowCommand

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

public struct WindowCommandEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public init() {}

    public func entities(for identifiers: [WindowCommandEntity.ID]) -> [WindowCommandEntity] { allEntities().identified(by: identifiers) { $0.id } }

    public func entities(matching text: String) -> [WindowCommandEntity] { allEntities().matching(text) { SearchableCandidate(title: $0.title, keywords: [$0.id]) } }

    public func allEntities() -> [WindowCommandEntity] { WindowCommandEntity.catalog }
}

public struct WindowEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Window")
    public static let defaultQuery = WindowEntityQuery()

    public let id: UUID
    @Property(title: "Title") public var title: String
    @Property(title: "App") public var app: String
    @Property(title: "Minimized") public var isMinimized: Bool
    @Property(title: "Hidden") public var isHidden: Bool
    @Property(title: "Full Screen") public var isFullscreen: Bool

    public init?(_ window: WindowSnapshot) {
        switch window.instance {
        case let instance?:
            id = instance
            (title, app, isMinimized, isHidden, isFullscreen) = (window.title, window.appName, window.isMinimized, window.isHidden, window.isFullscreen)
        case nil: return nil
        }
    }

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)", subtitle: "\(app)") }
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

    fileprivate func matching(_ text: String, by candidate: (Element) -> SearchableCandidate) -> Self {
        let matcher = SearchMatcher(text, matching: .words, folding: .localizedSearch)
        return matcher.isEmpty
            ? self
            : matcher.withMatching { _, match in
                compactMap { entry -> (entry: Element, distance: Double)? in
                    let fields = candidate(entry)
                    var contains: Bool {
                        fields.title.localizedStandardContains(text) || fields.subtitle?.localizedStandardContains(text) == true || fields.keywords.contains { $0.localizedStandardContains(text) }
                    }
                    return match(fields).map { (entry, $0.distance) } ?? (contains ? (entry, .infinity) : nil)
                }.sorted(using: KeyPathComparator(\.distance)).map(\.entry)
            }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WindowControlIntentsPackage: AppIntentsPackage, Sendable {}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public struct PlaceWindowIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Place Window"
    public static let description: IntentDescription? = IntentDescription("Applies a window placement, tiling, or layout command.")

    public static var parameterSummary: some ParameterSummary { Summary("Apply \(\.$command) to \(\.$window)") }

    @Parameter(title: "Command", description: "What happens to the window.") public var command: WindowCommandEntity
    @Parameter(title: "Window", description: "The window to place, or none for the window in use.") public var window: WindowEntity?
    @Dependency private var controller: WindowController

    public init() {}
    public init(command: WindowCommandEntity, window: WindowEntity? = nil) { (self.command, self.window) = (command, window) }

    public func perform() async throws(WindowControlError) -> some IntentResult & ReturnsValue<WindowEntity?> {
        let placed = try await controller.execute(command.command, target: window.map { .instance(id: $0.id) } ?? .focused).resolvedWindow
        return .result(value: placed.flatMap(WindowEntity.init))
    }
}

public struct ApplyWorkspaceLayoutIntent: ProgressReportingIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Apply Workspace Layout"

    public static let description: IntentDescription? = IntentDescription(
        "Arranges windows and launches apps for a saved layout. Some windows may fail or time out. Applying another layout ends the wait.")

    public static var parameterSummary: some ParameterSummary { Summary("Arrange windows as \(\.$layout)") }

    @Parameter(title: "Layout", description: "The saved arrangement of windows.") public var layout: WorkspaceLayoutEntity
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
    public static let title: LocalizedStringResource = "Capture Workspace Layout"
    public static let description: IntentDescription? = IntentDescription("Saves the desktop arrangement or opens it for review. Review can continue after this action finishes.")

    public static var parameterSummary: some ParameterSummary { Summary("Save the desktop as \(\.$layoutName)") { \.$review } }

    @Parameter(title: "Layout Name", description: "The name the layout is saved under.") public var layoutName: String
    @Parameter(title: "Review before Saving", description: "Choose the windows to keep before the layout is saved.", default: false) public var review: Bool
    @Dependency private var controller: WindowController

    public init() {}

    public func perform() async throws(WindowControlError) -> some IntentResult & ReturnsValue<WorkspaceLayoutEntity?> {
        let id = WorkspaceLayoutSnapshot.ID(UUID())
        _ = try await controller.execute(.workspace(.capture(named: layoutName, reviewing: review, id: id)))
        return .result(value: await controller.snapshot.workspaceLayouts.first { layout in layout.id == id }.map(WorkspaceLayoutEntity.init))
    }
}

public struct SwitchWorkspaceIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Switch Virtual Workspace"
    public static let description: IntentDescription? = IntentDescription("Switches the active virtual workspace slot.")

    public static var parameterSummary: some ParameterSummary { Summary("Switch to workspace \(\.$workspaceSlot)") }

    @Parameter(title: "Workspace", description: "The number of the workspace, from 1.") public var workspaceSlot: Int
    @Dependency private var controller: WindowController

    public init() {}
    public init(workspaceSlot: Int) { self.workspaceSlot = workspaceSlot }

    public func perform() async throws(WindowControlError) -> some IntentResult {
        _ = try await controller.execute(.workspace(.switchTo(slot: .init(rawValue: workspaceSlot))))
        return .result()
    }
}

public struct WorkspaceFocusFilter: SetFocusFilterIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let title: LocalizedStringResource = "Set Window Layout"
    public static let description: IntentDescription? = IntentDescription("Arranges windows as a saved layout when a Focus begins.")

    @Parameter(title: "Layout", description: "The layout to arrange when the Focus begins.") public var layout: WorkspaceLayoutEntity?
    @Dependency private var controller: WindowController

    public init() {}

    public var displayRepresentation: DisplayRepresentation { layout?.displayRepresentation ?? "No layout" }

    public func perform() async throws(WindowControlError) -> some IntentResult {
        try await layout?.apply(using: controller)
        return .result()
    }
}
