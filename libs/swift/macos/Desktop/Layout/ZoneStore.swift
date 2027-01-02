internal import Algorithms
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ZoneSurfaceKey: Hashable, Codable, Sendable {
    public let displayUUID: UUID
    public let spaceID: Tagged<Space, UInt64>
}

@MemberwiseInit(.public) public struct AppZoneKey: Hashable, Codable, Sendable {
    public let bundleID: String
    public let surface: ZoneSurfaceKey
    @Init(default: nil) public let role: String?
    @Init(default: nil) public let subrole: String?
}

public struct ZoneStore: Hashable, Codable, Sendable {
    public private(set) var layouts: [UUID: ZoneLayout] = [:]
    public private(set) var activeLayouts: [ZoneSurfaceKey: UUID] = [:]
    public private(set) var appMemory: [AppZoneKey: [Int]] = [:]

    public init() {}

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let layouts = try fields.decode([UUID: ZoneLayout].self, forKey: .layouts)
        let digits = layouts.values.compactMap(\.quickHotkey)
        try DecodingError.require(
            layouts.allSatisfy { id, layout in id == layout.id } && Set(digits).count == digits.count,
            .dataCorruptedError(forKey: .layouts, in: fields, debugDescription: "Each layout needs its own ID as key and a hotkey no other layout holds"))
        self.layouts = layouts
        let assigned = try fields.decode([ZoneSurfaceKey: UUID].self, forKey: .activeLayouts)
        activeLayouts = assigned.filter { _, layoutID in layouts[layoutID] != nil }
        appMemory = try fields.decode([AppZoneKey: [Int]].self, forKey: .appMemory).compactMapKeyedValues { app, zones in
            assigned[app.surface] == activeLayouts[app.surface] ? Self.distinct(zones) : nil
        }
    }

    public var quickHotkeys: [Int: UUID] { Dictionary(uniqueKeysWithValues: layouts.values.lazy.compactMap { layout in layout.quickHotkey.map { digit in (digit, layout.id) } }) }

    public func layout(for surface: ZoneSurfaceKey) -> ZoneLayout? { activeLayouts[surface].flatMap { layoutID in layouts[layoutID] } }
    public func layout(forQuickHotkey hotkey: Int) -> ZoneLayout? { layouts.values.first { layout in layout.quickHotkey == hotkey } }

    private static func distinct(_ zones: [Int]) -> [Int] { Array(zones.lazy.filter { zone in zone >= 0 }.uniqued()) }

    // --- [REGISTRATION]

    public consuming func registering(_ layout: ZoneLayout) -> Self {
        let previous = layout.quickHotkey.flatMap(self.layout(forQuickHotkey:))
        layouts[previous?.id ?? layout.id]?.quickHotkey = nil
        layouts[layout.id] = layout
        return self
    }

    public consuming func removing(_ layoutID: UUID) -> Self {
        let assigned = activeLayouts
        layouts[layoutID] = nil
        return retainingSurfaces { surface in assigned[surface] != layoutID }
    }

    public consuming func excludingDisplays(_ ids: Set<UUID>) -> Self { retainingSurfaces { surface in !ids.contains(surface.displayUUID) } }

    private consuming func retainingSurfaces(where isRetained: (ZoneSurfaceKey) -> Bool) -> Self {
        activeLayouts = activeLayouts.filter { surface, _ in isRetained(surface) }
        appMemory = appMemory.filter { app, _ in isRetained(app.surface) }
        return self
    }

    // --- [SURFACES]

    public consuming func assigning(_ layoutID: UUID, to surface: ZoneSurfaceKey) -> Self {
        activeLayouts[surface] = layouts[layoutID]?.id ?? activeLayouts[surface]
        return self
    }

    public consuming func remembering(_ zones: [Int], for app: AppZoneKey) -> Self {
        appMemory[app] = Self.distinct(zones)
        return self
    }

    public func rememberedZones(for app: AppZoneKey, in layout: ZoneLayout.Resolved) -> [Int] {
        let keys = app.bundleID.isEmpty ? [] : [app, AppZoneKey(bundleID: app.bundleID, surface: app.surface, role: app.role), AppZoneKey(bundleID: app.bundleID, surface: app.surface)]
        return keys.lazy.map { key in appMemory[key, default: []].filter { index in layout.rect(at: index) != nil } }.first { indices in !indices.isEmpty } ?? []
    }
}
