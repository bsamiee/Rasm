public import AppIntents
internal import Encoding
internal import Foundation
internal import Tagged
internal import Desktop

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowCommandEntity: AppEntity, Hashable, Sendable {
    // --- [CONSTANTS]

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Window Command")
    public static let defaultQuery = WindowCommandEntityQuery()

    public static let catalog: [Self] =
        PlacementPreset.allCases.map { preset in
            let title =
                switch preset {
                case .topLeft: "Top Left Quarter"
                case .topRight: "Top Right Quarter"
                case .bottomLeft: "Bottom Left Quarter"
                case .bottomRight: "Bottom Right Quarter"
                case .macOSCenter: "macOS Center"
                case .fill: "Fill Empty Space"
                default: preset.rawValue.replacingOccurrences(of: "-", with: " ").capitalized
                }
            return Self(id: preset.rawValue, title: title, command: preset.command)
        } + [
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

    // --- [PROPERTIES]

    public let id: String
    public let title: String
    public let command: WindowCommand

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }

    // --- [INITIALIZATION]

    public init(id: String, title: String, command: WindowCommand) { (self.id, self.title, self.command) = (id, title, command) }
}

public struct WindowCommandEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public init() {}

    public func entities(for identifiers: [WindowCommandEntity.ID]) -> [WindowCommandEntity] { WindowCommandEntity.catalog.filter { [wanted = Set(identifiers)] entity in wanted.contains(entity.id) } }

    public func entities(matching string: String) -> [WindowCommandEntity] {
        WindowCommandEntity.catalog.filter { [needle = string.trimmingCharacters(in: .whitespacesAndNewlines)] entity in
            needle.isEmpty || entity.title.localizedCaseInsensitiveContains(needle) || entity.id.localizedCaseInsensitiveContains(needle)
        }
    }

    public func allEntities() -> [WindowCommandEntity] { WindowCommandEntity.catalog }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WindowControlIntentsPackage: AppIntentsPackage, Sendable {}

public struct PlaceWindowIntent: AppIntent {
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Place Window"
    public static let description = IntentDescription("Applies a window placement, tiling, or layout command.")

    @Parameter(title: "Command") public var command: WindowCommandEntity
    @Parameter(title: "Window ID") public var windowID: Int?
    @Dependency private var controller: WindowController

    public init() {}

    public init(command: WindowCommandEntity, windowID: Int? = nil) { (self.command, self.windowID) = (command, windowID) }

    public func perform() async throws -> some IntentResult {
        let target: WindowTarget =
            try windowID.map { identifier throws(DomainError<ControlReason>) in
                switch WindowSnapshot.ID(exactly: identifier) {
                case let id?: .window(id: id)
                case nil: throw DomainError<ControlReason>(subject: "window target", reason: .unknownTarget("window:\(identifier)"))
                }
            } ?? .focused
        _ = try await controller.execute(command.command, target: target)
        return .result()
    }
}

public struct ApplyWorkspaceLayoutIntent: AppIntent {
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Apply Workspace Layout"
    public static let description = IntentDescription("Arranges windows and launches apps for a saved workspace layout.")

    @Parameter(title: "Layout Name") public var layoutName: String
    @Dependency private var controller: WindowController

    public init() {}

    public init(layoutName: String) { self.layoutName = layoutName }

    public func perform() async throws -> some IntentResult {
        _ = try await controller.execute(.workspace(action: .applyNamed(name: layoutName)))
        return .result()
    }
}

public struct CaptureWorkspaceLayoutIntent: AppIntent {
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Capture Workspace Layout"
    public static let description = IntentDescription("Saves the current arrangement of the desktop or opens a review before saving.")

    @Parameter(title: "Layout Name") public var layoutName: String
    @Parameter(title: "Review before Saving", default: false) public var review: Bool
    @Dependency private var controller: WindowController

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = try await controller.execute(.workspace(action: .capture(named: layoutName, reviewing: review)))
        return .result()
    }
}

public struct SwitchWorkspaceIntent: AppIntent {
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Switch Virtual Workspace"
    public static let description = IntentDescription("Switches the active virtual workspace slot.")

    @Parameter(title: "Workspace Slot") public var workspaceSlot: Int
    @Dependency private var controller: WindowController

    public init() {}

    public init(workspaceSlot: Int) { self.workspaceSlot = workspaceSlot }

    public func perform() async throws -> some IntentResult {
        _ = try await controller.execute(.workspace(action: .switchTo(slot: .init(rawValue: workspaceSlot))))
        return .result()
    }
}
