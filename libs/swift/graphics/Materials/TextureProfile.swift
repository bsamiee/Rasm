public import MaterialsLayout
public import OrderedCollections
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct TextureProfile: Equatable, Sendable {
    public struct Lane: Equatable, Sendable {
        public var property: material_property
        public var index: Int
        public var isInverted: Bool

        public init(_ property: material_property, index: Int = 0, isInverted: Bool = false) { (self.property, self.index, self.isInverted) = (property, index, isInverted) }

        var stored: material_property {
            switch property {
            case .resolved_roughness, .joined_roughness: .specular_roughness
            case .coat_resolved_roughness: .coat_roughness
            case .haze_resolved_roughness: .haze_roughness
            default: property
            }
        }

        func value(in texel: material_texel) -> Float {
            switch property {
            case .geometry_normal: SIMD3(material_slope_normal(texel.slope))[index]
            case .geometry_coat_normal: SIMD3(material_slope_normal(texel.coat_slope))[index]
            default: texel.float(at: Int(stored.rawValue) + index)
            }
        }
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

        var packing: [Lane] { lanes + (lanes.count == 2 ? [lanes[1]] : []) }

        func lanes(of texel: material_texel) -> SIMD4<Float> { packing.enumerated().reduce(into: .zero) { held, lane in held[lane.offset] = lane.element.value(in: texel) } }

        func stored(as name: String, in ranges: [ClosedRange<Float>], stating text: [(String, String)] = []) -> PictureFile {
            let file = PictureFile(name: name, lanes: packing.count, isDeep: depth == .sixteen, isColor: isColor, text: OrderedDictionary(text) { first, _ in first })
            return zip(packing, ranges).enumerated().reduce(into: file) { file, row in
                let (lane, range) = row.element
                let span = range.upperBound - range.lowerBound
                file.gain[row.offset] = span > 0 ? (lane.isInverted ? -1 : 1) / span : 0
                file.offset[row.offset] = (lane.isInverted ? 1 : 0) - range.lowerBound * file.gain[row.offset]
            }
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
    struct Row: Decodable {
        let suffix: String
        let channels: [String]
        let color: Bool?
        let depth: File.Depth?

        func file(naming listed: OrderedDictionary<String, MaterialLibrary.Channel>) throws(RenderingError) -> File {
            File(suffix, try channels.map { address throws(RenderingError) in try Lane(address, naming: listed) }, isColor: color ?? false, depth: depth ?? .eight)
        }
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

// --- [OPEN_PBR] ------------------------------------------------------------------------

extension MaterialLibrary {
    public var openPbr: TextureProfile {
        let taken: Set<material_property> = [.slope_variance, .slope_covariance, .coat_slope_variance, .coat_slope_covariance, .coat_thickness]
        let seen: [material_property: material_property] = [
            .specular_roughness: .resolved_roughness, .coat_roughness: .coat_resolved_roughness, .haze_roughness: .haze_resolved_roughness, .slope: .geometry_normal, .coat_slope: .geometry_coat_normal
        ]
        let files = (deliveries["open_pbr"]?.properties ?? []).filter { property in !taken.contains(property) }.flatMap { property -> [TextureProfile.File] in
            let shown = seen[property] ?? property
            let name = properties[property == .slope || property == .coat_slope ? shown : property]?.exchange ?? ""
            return properties[shown].map { channel in files(of: channel, named: name) } ?? []
        }
        return TextureProfile("OpenPBR", OrderedDictionary(files.map { file in (file.suffix, file) }) { first, _ in first }.values.elements)
    }

    private func files(of channel: Channel, named name: String) -> [TextureProfile.File] {
        let lanes = (0..<channel.lanes).map { lane in TextureProfile.Lane(channel.property, index: lane) }
        let single = channels.values.first { other in other.lanes == 1 && other.property.rawValue == channel.property.rawValue + 3 }
        let weight = single.map(\.exchange) ?? (channel.property == .emission ? "emission_luminance" : "\(name.replacing("_color", with: ""))_weight")
        let last: TextureProfile.Lane? = channel.isColor ? lanes.dropFirst(3).first.map { own in single.map { single in TextureProfile.Lane(single.property) } ?? own } : nil
        return switch last {
        case let last?: [TextureProfile.File(name, Array(lanes.prefix(3)), isColor: true, depth: .sixteen), TextureProfile.File(weight, [last], depth: .sixteen)]
        case nil: [TextureProfile.File(name, lanes, isColor: channel.isColor, depth: .sixteen)]
        }
    }
}
