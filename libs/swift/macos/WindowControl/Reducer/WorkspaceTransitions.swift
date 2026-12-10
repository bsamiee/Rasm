internal import CoreGraphics
internal import Files
public import Foundation
internal import Synchronization
public import System
public import WindowLayout
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public protocol LayoutStore: Sendable {
    func loadAll() async throws(ControlError) -> [WorkspaceLayoutSnapshot]
    func save(_ layout: WorkspaceLayoutSnapshot) async throws(ControlError)
    func delete(id: UUID) async throws(ControlError)
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct FileLayoutStore: LayoutStore, Sendable {
    public let directory: FilePath

    public init(directory: FilePath) {
        self.directory = directory
    }

    public func loadAll() throws(ControlError) -> [WorkspaceLayoutSnapshot] {
        let dirURL = directory.url
        let entries: [URL]
        do {
            entries =
                try dirURL.ifPresent {
                    try FileManager.default.contentsOfDirectory(
                        at: dirURL,
                        includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles],
                    )
                } ?? []
        } catch {
            throw ControlError(
                subject: directory.string,
                reason: .statePersistenceFailed(path: directory, detail: error.localizedDescription),
            )
        }
        let decoder = JSONDecoder()
        let jsonFiles =
            entries
            .filter { url in url.pathExtension == "json" }
            .sorted { lhs, rhs in lhs.lastPathComponent < rhs.lastPathComponent }
        return try jsonFiles.map { fileURL throws(ControlError) -> WorkspaceLayoutSnapshot in
            do {
                let data = try Data(contentsOf: fileURL)
                return try decoder.decode(WorkspaceLayoutSnapshot.self, from: data)
            } catch {
                throw ControlError(
                    subject: fileURL.lastPathComponent,
                    reason: .statePersistenceFailed(path: fileURL.filePath, detail: error.localizedDescription),
                )
            }
        }
    }

    public func save(_ layout: WorkspaceLayoutSnapshot) throws(ControlError) {
        let targetPath = filePath(for: layout.id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(layout)
            try targetPath.url.writeAtomically(data)
        } catch {
            throw ControlError(
                subject: layout.name,
                reason: .statePersistenceFailed(path: targetPath, detail: error.localizedDescription),
            )
        }
    }

    public func delete(id: UUID) throws(ControlError) {
        let targetPath = filePath(for: id)
        do {
            _ = try targetPath.url.ifPresent {
                try FileManager.default.removeItem(at: targetPath.url)
            }
        } catch {
            throw ControlError(
                subject: id.uuidString,
                reason: .statePersistenceFailed(path: targetPath, detail: error.localizedDescription),
            )
        }
    }

    private func filePath(for id: UUID) -> FilePath {
        directory.appending("\(id.uuidString).json")
    }
}

public final class InMemoryLayoutStore: LayoutStore, Sendable {
    private let storage: Mutex<[UUID: WorkspaceLayoutSnapshot]>

    public init(initial: [WorkspaceLayoutSnapshot] = []) {
        let map = Dictionary(uniqueKeysWithValues: initial.map { layout in (layout.id, layout) })
        storage = Mutex(map)
    }

    public func loadAll() throws(ControlError) -> [WorkspaceLayoutSnapshot] {
        storage.withLock { map in
            map.values.sorted { lhs, rhs in lhs.name < rhs.name }
        }
    }

    public func save(_ layout: WorkspaceLayoutSnapshot) throws(ControlError) {
        storage.withLock { map in
            map[layout.id] = layout
        }
    }

    public func delete(id: UUID) throws(ControlError) {
        _ = storage.withLock { map in
            map.removeValue(forKey: id)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum WorkspaceTransitions: Sendable {
    public static func captureCurrentDesktop(
        name: String,
        state: inout DesktopState,
        id: UUID = UUID(),
    ) -> [DesktopEffect] {
        let activeWindows = state.orderedWindows.filter { window in
            !window.isMinimized && !window.isHidden
        }
        let snapshots: [WorkspaceAppSnapshot] = activeWindows.compactMap { window in
            guard let display = state.display(for: window) else { return nil }
            let surface = state.surfaceKey(for: display)
            let matchedZone = state.zones.layout(for: surface)?.selectZone(
                at: CGPoint(x: window.frame.midX, y: window.frame.midY),
                in: display.usableBounds,
            )
            return WorkspaceAppSnapshot(
                bundleID: window.bundleID,
                displayUUID: display.uuid,
                normalizedFrame: DisplayFrame.normalizedRect(window.frame, within: display.usableBounds),
                zoneIndex: matchedZone,
                launchTarget: .appBundle(bundleID: window.bundleID),
            )
        }
        let layout = WorkspaceLayoutSnapshot(
            name: name,
            apps: snapshots,
            id: id,
            displays: state.displays,
        )
        state.workspaceLayouts[layout.id] = layout
        return [
            .persistWorkspaceLayout(layout),
            .flashToast(
                title: name,
                subtitle: "Captured \(snapshots.count) windows",
                displayID: state.activeDisplayID,
                duration: state.policy.flashDuration,
            ),
        ]
    }

    public static func saveLayout(
        _ layout: WorkspaceLayoutSnapshot,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        state.workspaceLayouts[layout.id] = layout
        return [.persistWorkspaceLayout(layout)]
    }

    public static func deleteLayout(
        id: UUID,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard state.workspaceLayouts.removeValue(forKey: id) != nil else { return [] }
        return [.deleteWorkspaceLayout(id: id)]
    }

    public static func applyLayout(
        id: UUID,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let layout = state.workspaceLayouts[id], let fallbackDisplay = state.activeDisplay ?? state.displays.first else {
            return []
        }

        var claimed = Set<CGWindowID>()
        let steps = layout.apps.map { appSnapshot in
            applyAppSnapshot(appSnapshot, fallbackDisplay: fallbackDisplay, claimed: &claimed, state: &state)
        }
        let requests = steps.compactMap(\.request)
        let launches = steps.compactMap(\.launch)
        let writeEffects: [DesktopEffect] = requests.isEmpty ? [] : [.writeFrames(requests)]
        let borderEffect = state.focusBorderEffects(affecting: claimed)
        let toast: DesktopEffect = .flashToast(
            title: layout.name,
            subtitle: "Applied workspace layout",
            displayID: state.activeDisplayID,
            duration: state.policy.flashDuration,
        )
        return launches + writeEffects + borderEffect + [toast]
    }

    private static func applyAppSnapshot(
        _ appSnapshot: WorkspaceAppSnapshot,
        fallbackDisplay: DisplayFrame,
        claimed: inout Set<CGWindowID>,
        state: inout DesktopState,
    ) -> (request: FrameWriteRequest?, launch: DesktopEffect?) {
        let destination = state.display(uuid: appSnapshot.displayUUID) ?? fallbackDisplay
        guard
            let matchedWindow = state.orderedWindows.first(where: { candidate in
                candidate.bundleID == appSnapshot.bundleID
                    && !claimed.contains(candidate.id)
                    && !candidate.isMinimized
                    && !candidate.isHidden
            })
        else {
            let launchTarget = appSnapshot.launchTarget ?? .appBundle(bundleID: appSnapshot.bundleID)
            return (nil, .launchTarget(target: launchTarget, bundleID: appSnapshot.bundleID))
        }
        claimed.insert(matchedWindow.id)
        let resolvedFrame = targetFrame(for: appSnapshot, on: destination, in: state)
        if destination.id != matchedWindow.displayID {
            state.ledger = state.ledger.retargetingScreen(for: matchedWindow.id, to: destination)
        }
        state.ledger = state.ledger.recording(
            resolvedFrame,
            previousFrame: matchedWindow.frame,
            for: matchedWindow.id,
            in: destination,
        )
        let targetSpace = state.activeSpaceByDisplay[destination.uuid]
        state.windows[matchedWindow.id] = matchedWindow.updating(
            frame: resolvedFrame,
            displayID: destination.id,
            spaceID: targetSpace,
        )
        let request = FrameWriteRequest(
            windowID: matchedWindow.id,
            pid: matchedWindow.pid,
            targetFrame: resolvedFrame,
            lane: .ordinary,
        )
        return (request, nil)
    }

    private static func targetFrame(
        for appSnapshot: WorkspaceAppSnapshot,
        on display: DisplayFrame,
        in state: DesktopState,
    ) -> CGRect {
        appSnapshot.zoneIndex.flatMap { zoneIndex in
            state.zones.layout(for: state.surfaceKey(for: display))?.combinedZonesRect([zoneIndex], in: display.usableBounds)
        }
            ?? DisplayFrame.clampedRect(
                DisplayFrame.denormalizedRect(appSnapshot.normalizedFrame, within: display.usableBounds),
                to: display.usableBounds,
                minSize: state.policy.minimumWindowSize,
            )
    }
}
