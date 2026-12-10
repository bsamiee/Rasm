public import CoreGraphics
internal import Encoding
public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable
@TaggedDecodable
public enum WorkspaceLaunchTarget: Hashable, Sendable {
    case appBundle(bundleID: String)
    case file(path: String)
    case url(urlString: String)
    case executable(path: String, arguments: [String])
}

public struct WorkspaceAppSnapshot: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let bundleID: String
    public let displayUUID: DisplayUUID
    public let normalizedFrame: CGRect
    public let zoneIndices: [Int]
    public let launchTarget: WorkspaceLaunchTarget?

    public var zoneIndex: Int? { zoneIndices.count == 1 ? zoneIndices.first : nil }

    public init(
        bundleID: String,
        displayUUID: DisplayUUID,
        normalizedFrame: CGRect,
        zoneIndices: [Int] = [],
        launchTarget: WorkspaceLaunchTarget? = nil,
    ) {
        self.bundleID = bundleID
        self.displayUUID = displayUUID
        self.normalizedFrame = normalizedFrame
        self.zoneIndices = zoneIndices
        self.launchTarget = launchTarget
    }

    public init(
        bundleID: String,
        displayUUID: DisplayUUID,
        normalizedFrame: CGRect,
        zoneIndex: Int?,
        launchTarget: WorkspaceLaunchTarget? = nil,
    ) {
        self.init(
            bundleID: bundleID,
            displayUUID: displayUUID,
            normalizedFrame: normalizedFrame,
            zoneIndices: zoneIndex.map { [$0] } ?? [],
            launchTarget: launchTarget,
        )
    }

    // --- [CODING]

    private enum CodingKeys: String, CodingKey {
        case bundleID
        case displayUUID
        case normalizedFrame
        case zoneIndex
        case zoneIndices
        case launchTarget
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            bundleID: try container.decode(String.self, forKey: .bundleID),
            displayUUID: try container.decode(DisplayUUID.self, forKey: .displayUUID),
            normalizedFrame: try container.decode(CGRect.self, forKey: .normalizedFrame),
            zoneIndices: try container.decodeIfPresent([Int].self, forKey: .zoneIndices)
                ?? (container.decodeIfPresent(Int.self, forKey: .zoneIndex).map { [$0] } ?? []),
            launchTarget: try container.decodeIfPresent(WorkspaceLaunchTarget.self, forKey: .launchTarget),
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bundleID, forKey: .bundleID)
        try container.encode(displayUUID, forKey: .displayUUID)
        try container.encode(normalizedFrame, forKey: .normalizedFrame)
        switch zoneIndices.count {
            case 0: break
            case 1: try container.encode(zoneIndices[0], forKey: .zoneIndex)
            default: try container.encode(zoneIndices, forKey: .zoneIndices)
        }
        try container.encodeIfPresent(launchTarget, forKey: .launchTarget)
    }
}

public struct WorkspaceLayoutSnapshot: Hashable, Codable, Sendable {
    public let id: UUID
    public let name: String
    public let displays: [DisplayFrame]
    public let apps: [WorkspaceAppSnapshot]

    public init(name: String, apps: [WorkspaceAppSnapshot], id: UUID = UUID(), displays: [DisplayFrame] = []) {
        self.id = id
        self.name = name
        self.displays = displays
        self.apps = apps
    }
}
