public import Foundation
public import MaterialsLayout
public import OrderedCollections
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct TextureProfile: Equatable, Sendable {
    public struct Lane: Equatable, Sendable {
        public var property: material_property
        public var index: Int
        public var isInverted: Bool

        public init(_ property: material_property, index: Int = 0, isInverted: Bool = false) { (self.property, self.index, self.isInverted) = (property, index, isInverted) }
    }

    public struct File: Equatable, Sendable {
        public enum Depth: String, Decodable, Sendable {
            case eight = "UINT8"
            case sixteen = "UINT16"
        }

        public var suffix: String
        public var lanes: [Lane]
        public var isColor: Bool
        public var depth: Depth

        public init(_ suffix: String, _ lanes: [Lane], isColor: Bool = false, depth: Depth = .eight) {
            (self.suffix, self.lanes, self.isColor, self.depth) = (suffix, lanes, isColor, depth)
        }
    }

    public var name: String
    public var files: [File]

    public init(_ name: String, _ files: [File]) { (self.name, self.files) = (name, files) }

    public var properties: OrderedSet<material_property> { OrderedSet(files.flatMap { file in file.lanes.map(\.property) }) }

    func holds(_ property: material_property, lane: Int) -> Bool { files.contains { file in file.lanes.contains { held in held.property == property && held.index == lane } } }
}

// --- [LISTING] -------------------------------------------------------------------------

extension TextureProfile {
    private struct Row: Decodable {
        let suffix: String
        let channels: [String]
        let color: Bool?
        let depth: File.Depth?
    }

    private struct Listing: Decodable { let profiles: [String: [Row]] }

    static func listed(in listing: Data, naming channels: OrderedDictionary<String, MaterialLibrary.Channel>) throws(RenderingError) -> OrderedDictionary<String, Self> {
        let stated = try RenderingError.bridging(as: { .renderFailed($0) }) { try JSONDecoder().decode(Listing.self, from: listing) }
        let profiles = try stated.profiles.sorted { one, other in one.key < other.key }.map { name, rows throws(RenderingError) in
            let files = try rows.map { row throws(RenderingError) in
                File(row.suffix, try row.channels.map { address throws(RenderingError) in try Lane(address, naming: channels) }, isColor: row.color ?? false, depth: row.depth ?? .eight)
            }
            return (name, Self(name, files))
        }
        return OrderedDictionary(uniqueKeysWithValues: profiles)
    }
}

extension TextureProfile.Lane {
    init(_ address: String, naming channels: OrderedDictionary<String, MaterialLibrary.Channel>) throws(RenderingError) {
        let parts = address.drop { letter in letter == "-" }.split(separator: ".")
        let name = parts.first.map { part in String(part) } ?? ""
        let index = parts.count < 2 ? 0 : Int(parts[1])
        switch (channels[name] ?? channels.values.first { channel in channel.exchange == name }, index) {
        case (let channel?, let index?) where index < channel.lanes: self.init(channel.property, index: index, isInverted: address.hasPrefix("-"))
        default: throw .functionNotFound([address])
        }
    }
}
