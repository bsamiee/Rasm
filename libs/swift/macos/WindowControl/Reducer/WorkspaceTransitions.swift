public import CoreGraphics
internal import Encoding
internal import Errors
internal import Files
public import Foundation
internal import OrderedCollections
internal import System
public import Tagged
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

@TaggedCodable public enum WorkspaceLaunchTarget: Hashable, Sendable {
    case appBundle(bundleID: String)
    case file(url: URL)
    case url(url: URL)
    case executable(url: URL, arguments: [String])
}

public struct WorkspaceAppSnapshot: Hashable, Codable, Sendable {
    public let bundleID: String
    public let displayUUID: UUID
    public let normalizedFrame: CGRect
    public let zoneIndices: [Int]
    public let launchTarget: WorkspaceLaunchTarget?
}

public struct WorkspaceLayoutSnapshot: Identifiable, Hashable, Codable, Sendable {
    public let id: Tagged<Self, UUID>
    public let name: String
    public let displays: [DisplayFrame]
    public let apps: [WorkspaceAppSnapshot]
}

// --- [SERVICES] ------------------------------------------------------------------------

struct LayoutPersistence: Sendable {
    // --- [OPERATIONS]

    let loadAll: @Sendable () async throws(DomainError<ControlReason>) -> [WorkspaceLayoutSnapshot]
    let save: @Sendable (WorkspaceLayoutSnapshot) async throws(DomainError<ControlReason>) -> Void
    let delete: @Sendable (WorkspaceLayoutSnapshot.ID) async throws(DomainError<ControlReason>) -> Void

    // --- [FILE]

    static func file(directory: FilePath) -> Self {
        let path: @Sendable (WorkspaceLayoutSnapshot.ID) -> FilePath = { id in directory.appending("\(id.rawValue.uuidString).json") }
        return Self(
            loadAll: { () throws(DomainError<ControlReason>) in
                try persisting(directory) { url in try url.ifPresent { try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) } ?? [] }
                    .filter { file in file.pathExtension == "json" }.sorted { lhs, rhs in lhs.lastPathComponent < rhs.lastPathComponent }.map { file throws(DomainError<ControlReason>) in
                        try persisting(file.filePath) { url in try JSONLines.decode(WorkspaceLayoutSnapshot.self, from: Data(contentsOf: url)) }
                    }
            },
            save: { layout throws(DomainError<ControlReason>) in
                try persisting(path(layout.id)) { url in try url.writeAtomically(JSONLines.encode(layout, using: JSONLines.encoder(keyOrder: .sorted))) }
            }, delete: { id throws(DomainError<ControlReason>) in _ = try persisting(path(id)) { url in try url.ifPresent { try FileManager.default.removeItem(at: url) } } })
    }

    private static func persisting<Value>(_ path: FilePath, _ body: (URL) throws -> Value) throws(DomainError<ControlReason>) -> Value {
        try DomainError<ControlReason>.catching(subject: path.string, as: { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }) { try body(path.url) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    // --- [LAYOUTS]

    mutating func saveWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        workspaceLayouts[layout.id] = layout
        return [.persistWorkspaceLayout(layout)]
    }

    mutating func captureWorkspaceLayout(named name: String, id: WorkspaceLayoutSnapshot.ID) -> [DesktopEffect] {
        let apps: [WorkspaceAppSnapshot] = orderedWindows.filter(\.isVisible).compactMap { window in
            display(for: window).map { display in
                WorkspaceAppSnapshot(
                    bundleID: window.bundleID, displayUUID: display.uuid, normalizedFrame: DisplayFrame.normalizedRect(window.frame, within: display.usableBounds),
                    zoneIndices: zoneIndices(covering: window, on: display), launchTarget: .appBundle(bundleID: window.bundleID))
            }
        }
        let toast: DesktopEffect = .flashToast(title: name, subtitle: String(localized: "Captured \(apps.count) windows"), displayID: activeDisplayID)
        return saveWorkspaceLayout(WorkspaceLayoutSnapshot(id: id, name: name, displays: displays, apps: apps)) + [toast]
    }

    mutating func applyWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        let running = Dictionary(grouping: orderedWindows.filter(\.isVisible), by: \.bundleID)
        let groups: [(apps: [WorkspaceAppSnapshot], windows: [WindowSnapshot])] = OrderedDictionary(grouping: layout.apps, by: \.bundleID).map { bundleID, apps in (apps, running[bundleID] ?? []) }
        let frames: [(WindowSnapshot.ID, CGRect)] = groups.flatMap { group in zip(group.apps, group.windows) }.compactMap { app, window in
            (display(uuid: app.displayUUID) ?? activeDisplay).map { display in (window.id, workspaceFrame(for: app, on: display)) }
        }
        let launches: [DesktopEffect] = groups.flatMap { group in group.apps.dropFirst(group.windows.count) }.map { app in
            .launchTarget(target: app.launchTarget ?? .appBundle(bundleID: app.bundleID), bundleID: app.bundleID)
        }
        let toast: DesktopEffect = .flashToast(title: layout.name, subtitle: String(localized: "Applied workspace layout"), displayID: activeDisplayID)
        return launches + commitFrames(Dictionary(uniqueKeysWithValues: frames)) + [toast]
    }

    // --- [ZONES]

    private func zoneIndices(covering window: WindowSnapshot, on display: DisplayFrame) -> [Int] {
        let surface = ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID)
        return zones.layout(for: surface).flatMap { layout in
            let rects = layout.resolvedZoneRects(in: display.usableBounds)
            let contained = rects.indices.filter { index in !rects[index].isEmpty && window.frame.contains(rects[index]) }
            return [rememberedZones(for: window, on: surface) ?? [], contained].first { indices in layout.combinedZonesRect(indices, in: display.usableBounds) == window.frame }
        } ?? []
    }

    private func workspaceFrame(for app: WorkspaceAppSnapshot, on display: DisplayFrame) -> CGRect {
        zones.layout(for: surfaceKey(for: display)).flatMap { layout in
            let rects = layout.resolvedZoneRects(in: display.usableBounds)
            return app.zoneIndices.allSatisfy { index in rects.indices.contains(index) && !rects[index].isEmpty } ? layout.combinedZonesRect(app.zoneIndices, in: display.usableBounds) : nil
        } ?? DisplayFrame.clampedRect(DisplayFrame.denormalizedRect(app.normalizedFrame, within: display.usableBounds), to: display.usableBounds, minSize: policy.minimumWindowSize)
    }
}
