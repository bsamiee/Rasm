public import MaterialsLayout
public import OrderedCollections
internal import Rendering
internal import ShadingLayout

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

        var address: Int { Int(property.rawValue) + index }
    }

    public struct File: Equatable, Sendable {
        public enum Depth: String, Codable, Sendable {
            case eight = "UINT8"
            case sixteen = "UINT16"
        }

        public var suffix: String
        public var lanes: [Lane]
        public var isColor: Bool
        public var depth: Depth

        public init(_ suffix: String, _ lanes: [Lane], isColor: Bool = false, depth: Depth = .eight) { (self.suffix, self.lanes, self.isColor, self.depth) = (suffix, lanes, isColor, depth) }

        var packing: [Lane] { lanes + (lanes.count == 2 ? [lanes[1]] : []) }

        func reading(in library: MaterialLibrary) -> @Sendable (material_texel) -> SIMD4<Float> {
            let parts = Array(OrderedDictionary(grouping: packing.enumerated()) { row in row.element.property })
            return { texel in
                withUnsafePointer(to: texel) { pointer in
                    parts.reduce(into: SIMD4<Float>.zero) { held, part in
                        var value = SIMD4<Float>.zero
                        unsafe library.runtime.texel_value(pointer, part.key, &value)
                        part.value.forEach { place, lane in held[place] = value[lane.index] }
                    }
                }
            }
        }

        func stored(as name: String, in ranges: [ClosedRange<Float>], stating text: [(String, String)] = []) -> PictureFile {
            let packed = packing
            let file = PictureFile(name: name, lanes: packed.count, isDeep: depth == .sixteen, isColor: isColor, text: OrderedDictionary(text) { first, _ in first })
            return zip(packed, ranges).enumerated().reduce(into: file) { file, row in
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

    public var properties: OrderedSet<material_property> { OrderedSet(files.lazy.flatMap(\.lanes).map(\.property)) }
}

// --- [TAKING_IN]

extension TextureProfile {
    struct Surface: Sendable {
        let sunk: Set<material_property>
        let white: Float?
        private let library: MaterialLibrary
        private let isRaised: Bool
        private let isJoined: Bool
        private let taken: SIMD4<Float>

        init(_ profile: TextureProfile, of found: MaterialFindings) {
            library = found.library
            let properties = profile.properties
            let addresses = Set(profile.files.lazy.flatMap(\.lanes).map(\.address))
            func holds(_ property: material_property, lane: Int = 0) -> Bool { addresses.contains(Int(property.rawValue) + lane) }
            let layers: [material_property] = [.coat, .subsurface, .transmission, .fluorescence]
            let isBare = { (layer: material_property) in !holds(layer) && !holds(layer, lane: 3) }
            let bare: [material_property] = properties.contains(.color) ? layers.filter(isBare) : []
            sunk = bare.contains { layer in found.range(layer, lane: 3).upperBound > 0 } ? Set(bare) : []
            white = holds(.emission) && !holds(.emission, lane: 3) ? found.range(.emission, lane: 3).upperBound : nil
            isRaised = holds(.height) && !holds(.coat_height)
            isJoined = properties.contains(.joined_roughness) || properties.contains(.joined_direction)
            taken = SIMD4(layers.map { layer in bare.contains(layer) ? 1 : 0 })
        }

        func sources(of property: material_property) -> [material_property] {
            switch property {
            case .height where isRaised: [.coat_height]
            case .slope where !sunk.isEmpty: [.slope, .coat_slope]
            case .slope_variance where !sunk.isEmpty: [.slope_variance, .coat_slope_variance]
            case .slope_covariance where !sunk.isEmpty: [.slope_covariance, .coat_slope_covariance]
            default: [property]
            }
        }

        func isStated(_ property: material_property) -> Bool {
            let owner = library.weights[property]?.lane.property ?? property
            return !sunk.contains(owner) && !(isJoined && owner == .haze)
        }

        func lowered(_ texel: material_texel) -> material_texel {
            var held = texel
            let light: Float = white.map { white in white > 0 ? texel.surface.emission.w / white : 0 } ?? 1
            held.height = isRaised ? texel.coat_height : texel.height
            held.surface.emission *= SIMD4(light, light, light, 1)
            var layers = held.surface
            (layers.coat.w, layers.subsurface.w, layers.transmission.w) = (layers.coat.w * taken.x, layers.subsurface.w * taken.y, layers.transmission.w * taken.z)
            layers.fluorescence.w *= taken.w
            return sunk.isEmpty ? held : material_layers_taken(held, layers, isJoined, library.daylight(layers))
        }
    }
}

// --- [LISTING]

extension TextureProfile {
    struct Row: Codable {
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
        let inverted = address.hasPrefix("-")
        let parts = address.dropFirst(inverted ? 1 : 0).split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let name = parts.first.map { part in String(part) } ?? ""
        let index = parts.count < 2 ? 0 : Int(parts[1])
        switch (channels[name] ?? channels.values.first { channel in channel.exchange == name }, index) {
        case (let channel?, let index?) where (0..<channel.lanes).contains(index): self.init(channel.property, index: index, isInverted: inverted)
        default: throw .functionNotFound([address])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    public var openPbr: TextureProfile {
        let taken: Set<material_property> = [.slope_variance, .slope_covariance, .coat_slope_variance, .coat_slope_covariance, .coat_thickness, .fluorescence, .fluorescence_band]
        let seen: [material_property: material_property] = [
            .specular_roughness: .resolved_roughness, .coat_roughness: .coat_resolved_roughness, .haze_roughness: .haze_resolved_roughness, .slope: .geometry_normal, .coat_slope: .geometry_coat_normal
        ]
        let files = (deliveries[MaterialFormat.materialX.delivery]?.properties ?? []).filter { property in !taken.contains(property) }.flatMap { property -> [TextureProfile.File] in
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
