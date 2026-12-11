public import Errors
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
public import Foundation
internal import PrivateSPI.SkyLightSpaces

// --- [TYPES] ---------------------------------------------------------------------------

public enum NativeSpaceTarget: Equatable, Hashable, Sendable {
    case space(Int)
    case previous
    case next
    case spaceID(UInt64)

    public var symbolicHotKeyID: UInt32? {
        switch self {
            case .previous: 79
            case .next: 81
            case .space(let index) where (1...16).contains(index): UInt32(117 + index)
            case .space, .spaceID: nil
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SpaceSwitchPolicy: Equatable, Sendable {
    public let settleDuration: Duration

    public init(settleDuration: Duration = .milliseconds(250)) {
        self.settleDuration = settleDuration
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct SpaceSwitchClient: Sendable {
    package var managedDisplays: @Sendable () -> [ManagedDisplayRecord]
    package var setCurrentSpace: @Sendable (Int32, String, UInt64) -> Bool
    package var setSpacesVisible: @Sendable (Int32, [UInt64], Bool) -> Bool

    package init(
        managedDisplays: @escaping @Sendable () -> [ManagedDisplayRecord] = { [] },
        setCurrentSpace: @escaping @Sendable (Int32, String, UInt64) -> Bool = { _, _, _ in false },
        setSpacesVisible: @escaping @Sendable (Int32, [UInt64], Bool) -> Bool = { _, _, _ in false },
    ) {
        self.managedDisplays = managedDisplays
        self.setCurrentSpace = setCurrentSpace
        self.setSpacesVisible = setSpacesVisible
    }
}

public final class SpaceSwitcher: Sendable {
    // --- [STATE]

    private let connection: ServerConnection
    private let catalog: WindowCatalog
    private let client: SpaceSwitchClient?
    private let policy: SpaceSwitchPolicy
    private let clock: any Clock<Duration>

    // --- [INITIALIZATION]

    public init(
        connection: ServerConnection,
        catalog: WindowCatalog? = nil,
        policy: SpaceSwitchPolicy = .init(),
        clock: any Clock<Duration> = ContinuousClock(),
    ) {
        self.connection = connection
        self.catalog = catalog ?? WindowCatalog(connection: connection)
        self.client = nil
        self.policy = policy
        self.clock = clock
    }

    package init(
        connection: ServerConnection,
        client: SpaceSwitchClient,
        policy: SpaceSwitchPolicy = .init(),
        clock: any Clock<Duration> = ContinuousClock(),
    ) {
        self.connection = connection
        self.catalog = WindowCatalog(connection: connection)
        self.client = client
        self.policy = policy
        self.clock = clock
    }

    // --- [OPERATIONS]

    public func switchToNativeSpace(
        _ target: NativeSpaceTarget,
        on displayUUID: UUID? = nil,
    ) async throws(DomainError<WindowServerReason>) {
        guard !Task.isCancelled else {
            throw DomainError<WindowServerReason>(subject: "native space \(target)", reason: .cancelled)
        }
        let displays = client?.managedDisplays() ?? catalog.managedDisplays()
        let selectedDisplay: ManagedDisplayRecord? =
            switch (displayUUID, target) {
                case (let uuid?, _): displays.first { display in display.displayUUID == uuid }
                case (nil, .spaceID(let id)): displays.first { display in display.spaces.contains { space in space.id == id } }
                case (nil, _): displays.first { display in !display.spaces.isEmpty }
            }
        guard let display = selectedDisplay else {
            throw DomainError<WindowServerReason>(subject: "managed display", reason: .absent)
        }
        let destinationSpaceID = try Self.resolveSpaceID(for: target, in: display)
        let switched =
            client?.setCurrentSpace(connection.sharedConnectionID, display.displayUUID.uuidString, destinationSpaceID)
            ?? rasm_sls_managed_display_space_set(connection.sharedConnectionID, display.displayUUID.uuidString as CFString, destinationSpaceID)
        guard switched else {
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "SLSManagedDisplaySetCurrentSpace(\(destinationSpaceID))")
        }
        if policy.settleDuration > .zero {
            do {
                try await clock.sleep(for: policy.settleDuration)
            } catch {
                throw DomainError<WindowServerReason>(subject: "native space \(target)", reason: .cancelled)
            }
        }
    }

    public func setSpacesVisible(_ visible: Bool, spaceIDs: [UInt64]) throws(DomainError<WindowServerReason>) {
        guard !spaceIDs.isEmpty else { return }
        let updated =
            client?.setSpacesVisible(connection.sharedConnectionID, spaceIDs, visible)
            ?? rasm_sls_spaces_visibility_set(connection.sharedConnectionID, spaceIDs.span, visible)
        guard updated else {
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: visible ? "SLSShowSpaces" : "SLSHideSpaces")
        }
    }

    // --- [RESOLUTION]

    private static func resolveSpaceID(
        for target: NativeSpaceTarget,
        in display: ManagedDisplayRecord,
    ) throws(DomainError<WindowServerReason>) -> UInt64 {
        let spaces = display.spaces
        let resolved: UInt64? =
            switch target {
                case .spaceID(let id):
                    spaces.first { space in space.id == id }?.id
                case .space(let index):
                    index > 0 && index <= spaces.count ? spaces[index - 1].id : nil
                case .previous:
                    adjacentSpaceID(offset: -1, in: display)
                case .next:
                    adjacentSpaceID(offset: 1, in: display)
            }
        guard let resolved, resolved != 0 else {
            throw DomainError<WindowServerReason>(subject: "native space \(target)", reason: .refused)
        }
        return resolved
    }

    private static func adjacentSpaceID(offset: Int, in display: ManagedDisplayRecord) -> UInt64? {
        guard
            let currentID = display.currentSpaceID,
            let currentIndex = display.spaces.firstIndex(where: { space in space.id == currentID })
        else { return nil }
        let targetIndex = currentIndex + offset
        return display.spaces.indices.contains(targetIndex) ? display.spaces[targetIndex].id : nil
    }
}
