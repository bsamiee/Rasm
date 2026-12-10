@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
public import Foundation
internal import PrivateSPI.SkyLightSpaces
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum NativeSpaceTarget: Equatable, Hashable, Sendable {
    case space(Int)
    case previous
    case next
    case spaceID(SpaceID)
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct SpaceSwitchClient: Sendable {
    package var managedDisplays: @Sendable () -> [ManagedDisplayRecord]
    package var setCurrentSpace: @Sendable (Int32, String, SpaceID) -> Bool
    package var setSpacesVisible: @Sendable (Int32, [SpaceID], Bool) -> Bool

    package init(
        managedDisplays: @escaping @Sendable () -> [ManagedDisplayRecord] = { [] },
        setCurrentSpace: @escaping @Sendable (Int32, String, SpaceID) -> Bool = { _, _, _ in false },
        setSpacesVisible: @escaping @Sendable (Int32, [SpaceID], Bool) -> Bool = { _, _, _ in false },
    ) {
        self.managedDisplays = managedDisplays
        self.setCurrentSpace = setCurrentSpace
        self.setSpacesVisible = setSpacesVisible
    }

    package static func live(catalog: WindowCatalog) -> Self {
        Self(
            managedDisplays: { catalog.managedDisplays() },
            setCurrentSpace: { connectionID, displayUUID, spaceID in
                rasm_sls_managed_display_space_set(connectionID, displayUUID as CFString, spaceID)
            },
            setSpacesVisible: { connectionID, spaceIDs, visible in
                guard !spaceIDs.isEmpty else { return true }
                return rasm_sls_spaces_visibility_set(connectionID, spaceIDs.span, visible)
            },
        )
    }
}

public final class SpaceSwitcher: Sendable {
    // --- [PROPERTIES]

    private let connection: ServerConnection
    private let client: SpaceSwitchClient

    // --- [INITIALIZATION]

    public convenience init(connection: ServerConnection, catalog: WindowCatalog? = nil) {
        let resolvedCatalog = catalog ?? WindowCatalog(connection: connection)
        self.init(connection: connection, client: .live(catalog: resolvedCatalog))
    }

    package init(connection: ServerConnection, client: SpaceSwitchClient) {
        self.connection = connection
        self.client = client
    }

    // --- [OPERATIONS]

    public func switchToNativeSpace(
        _ target: NativeSpaceTarget,
        on displayUUID: DisplayUUID? = nil,
    ) throws(WindowServerError) {
        let displays = client.managedDisplays()
        let selectedDisplay: ManagedDisplayRecord? =
            if let displayUUID {
                displays.first { display in display.displayUUID == displayUUID }
            } else {
                displays.first { display in !display.spaces.isEmpty }
            }
        guard let display = selectedDisplay else {
            throw WindowServerError(subject: "managed display", reason: .absent)
        }
        let destinationSpaceID = try resolveSpaceID(for: target, in: display)
        guard client.setCurrentSpace(connection.sharedConnectionID, display.displayUUID.uuidString, destinationSpaceID) else {
            throw WindowServerError(CGError.cannotComplete, subject: "SLSManagedDisplaySetCurrentSpace(\(destinationSpaceID))")
        }
    }

    public func setSpacesVisible(_ visible: Bool, spaceIDs: [SpaceID]) throws(WindowServerError) {
        guard !spaceIDs.isEmpty else { return }
        guard client.setSpacesVisible(connection.sharedConnectionID, spaceIDs, visible) else {
            throw WindowServerError(CGError.cannotComplete, subject: visible ? "SLSShowSpaces" : "SLSHideSpaces")
        }
    }

    // --- [PRIVATE_HELPERS]

    private func resolveSpaceID(
        for target: NativeSpaceTarget,
        in display: ManagedDisplayRecord,
    ) throws(WindowServerError) -> SpaceID {
        let spaces = display.spaces
        let resolved: SpaceID? =
            switch target {
                case .spaceID(let id):
                    id != 0 ? id : nil
                case .space(let oneBasedIndex):
                    spaces.indices.contains(oneBasedIndex - 1) ? spaces[oneBasedIndex - 1].id : nil
                case .previous:
                    adjacentSpaceID(offset: -1, in: display)
                case .next:
                    adjacentSpaceID(offset: 1, in: display)
            }
        guard let resolved else {
            throw WindowServerError(subject: "native space \(target)", reason: .refused)
        }
        return resolved
    }

    private func adjacentSpaceID(offset: Int, in display: ManagedDisplayRecord) -> SpaceID? {
        guard
            let currentID = display.currentSpaceID,
            let currentIndex = display.spaces.firstIndex(where: { space in space.id == currentID })
        else { return nil }
        let targetIndex = currentIndex + offset
        return display.spaces.indices.contains(targetIndex) ? display.spaces[targetIndex].id : nil
    }
}
