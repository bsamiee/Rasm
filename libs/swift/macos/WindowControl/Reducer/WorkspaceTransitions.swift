public import Errors
internal import CoreGraphics
internal import Encoding
internal import Files
public import Foundation
public import System
public import WindowLayout
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

public struct LayoutPersistence: Sendable {
    // --- [OPERATIONS]

    public let loadAll: @Sendable () async throws(DomainError<ControlReason>) -> [WorkspaceLayoutSnapshot]
    public let save: @Sendable (WorkspaceLayoutSnapshot) async throws(DomainError<ControlReason>) -> Void
    public let delete: @Sendable (UUID) async throws(DomainError<ControlReason>) -> Void

    public init(
        loadAll: @escaping @Sendable () async throws(DomainError<ControlReason>) -> [WorkspaceLayoutSnapshot],
        save: @escaping @Sendable (WorkspaceLayoutSnapshot) async throws(DomainError<ControlReason>) -> Void,
        delete: @escaping @Sendable (UUID) async throws(DomainError<ControlReason>) -> Void,
    ) {
        self.loadAll = loadAll
        self.save = save
        self.delete = delete
    }

    // --- [FILE]

    public static func file(directory: FilePath) -> Self {
        Self(
            loadAll: { () throws(DomainError<ControlReason>) in
                let entries: [URL]
                do {
                    entries =
                        try directory.url.ifPresent {
                            try FileManager.default.contentsOfDirectory(
                                at: directory.url,
                                includingPropertiesForKeys: nil,
                                options: [.skipsHiddenFiles],
                            )
                        } ?? []
                } catch {
                    throw DomainError<ControlReason>(subject: directory.string, reason: .statePersistenceFailed(path: directory, cause: error as NSError))
                }
                return try entries.filter { file in file.pathExtension == "json" }.sorted { lhs, rhs in lhs.lastPathComponent < rhs.lastPathComponent }.map {
                    file throws(DomainError<ControlReason>) in
                    do {
                        return try JSONLines.decode(WorkspaceLayoutSnapshot.self, from: Data(contentsOf: file))
                    } catch {
                        throw DomainError<ControlReason>(
                            subject: file.lastPathComponent,
                            reason: .statePersistenceFailed(path: file.filePath, cause: error as NSError),
                        )
                    }
                }
            },
            save: { layout throws(DomainError<ControlReason>) in
                let path = directory.appending("\(layout.id.uuidString).json")
                do {
                    try path.url.writeAtomically(JSONLines.encode(layout, using: JSONLines.encoder(keyOrder: .sorted)))
                } catch {
                    throw DomainError<ControlReason>(subject: layout.name, reason: .statePersistenceFailed(path: path, cause: error as NSError))
                }
            },
            delete: { id throws(DomainError<ControlReason>) in
                let path = directory.appending("\(id.uuidString).json")
                do {
                    _ = try path.url.ifPresent { try FileManager.default.removeItem(at: path.url) }
                } catch {
                    throw DomainError<ControlReason>(subject: id.uuidString, reason: .statePersistenceFailed(path: path, cause: error as NSError))
                }
            },
        )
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
            let surface = ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID)
            let matchedZones: [Int] =
                state.zones.layout(for: surface).map { layout -> [Int] in
                    let rects = layout.resolvedZoneRects(in: display.usableBounds)
                    let contained: [Int] = rects.indices.filter { !rects[$0].isEmpty && window.frame.contains(rects[$0]) }
                    let remembered: [Int] = ZoneTransitions.rememberedZones(for: window, on: surface, in: state) ?? []
                    return [remembered, contained].first { indices in
                        layout.combinedZonesRect(indices, in: display.usableBounds) == window.frame
                    } ?? []
                } ?? []
            return WorkspaceAppSnapshot(
                bundleID: window.bundleID,
                displayUUID: display.uuid,
                normalizedFrame: DisplayFrame.normalizedRect(window.frame, within: display.usableBounds),
                zoneIndices: matchedZones,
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

        let candidates = Dictionary(
            grouping: state.orderedWindows.filter { window in !window.isMinimized && !window.isHidden },
            by: \.bundleID,
        )
        let indicesByBundle: [String: [Int]] = Dictionary(grouping: layout.apps.indices) { index in
            layout.apps[index].bundleID
        }
        let pairs: [(Int, WindowSnapshot)] = indicesByBundle.flatMap { (bundleID: String, indices: [Int]) -> [(Int, WindowSnapshot)] in
            let bundleWindows: [WindowSnapshot] = candidates[bundleID] ?? []
            return Array(zip(indices, bundleWindows))
        }
        let matches: [Int: WindowSnapshot] = Dictionary(uniqueKeysWithValues: pairs)
        let steps = layout.apps.indices.map { index in
            applyAppSnapshot(layout.apps[index], matchedWindow: matches[index], fallbackDisplay: fallbackDisplay, state: &state)
        }
        let requests = steps.compactMap(\.request)
        let launches = steps.compactMap(\.launch)
        let writeEffects: [DesktopEffect] = requests.isEmpty ? [] : [.writeFrames(requests)]
        let borderEffect = state.focusBorderEffects(affecting: Set(matches.values.map(\.id)))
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
        matchedWindow: WindowSnapshot?,
        fallbackDisplay: DisplayFrame,
        state: inout DesktopState,
    ) -> (request: FrameWriteRequest?, launch: DesktopEffect?) {
        let destination = state.display(uuid: appSnapshot.displayUUID) ?? fallbackDisplay
        guard let matchedWindow else {
            let launchTarget = appSnapshot.launchTarget ?? .appBundle(bundleID: appSnapshot.bundleID)
            return (nil, .launchTarget(target: launchTarget, bundleID: appSnapshot.bundleID))
        }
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
        state.windows[matchedWindow.id] = matchedWindow.with { next in
            next.frame = resolvedFrame
            next.displayID = destination.id
            next.spaceID = targetSpace ?? next.spaceID
        }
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
        let zoneFrame = state.zones.layout(for: state.surfaceKey(for: display)).flatMap { layout in
            let rects = layout.resolvedZoneRects(in: display.usableBounds)
            return appSnapshot.zoneIndices.allSatisfy { rects.indices.contains($0) && !rects[$0].isEmpty }
                ? layout.combinedZonesRect(appSnapshot.zoneIndices, in: display.usableBounds)
                : nil
        }
        return zoneFrame
            ?? DisplayFrame.clampedRect(
                DisplayFrame.denormalizedRect(appSnapshot.normalizedFrame, within: display.usableBounds),
                to: display.usableBounds,
                minSize: state.policy.minimumWindowSize,
            )
    }
}
