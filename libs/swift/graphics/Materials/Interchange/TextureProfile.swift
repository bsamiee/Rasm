internal import Algorithms
internal import Encoding
internal import Foundation
public import MaterialsLayout
public import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct TextureProfile: Equatable, Sendable {
    public struct Lane: Equatable, Sendable {
        public var property: material_property
        public var index: Int
        public var isInverted: Bool

        public init(_ property: material_property, index: Int = 0, isInverted: Bool = false) { (self.property, self.index, self.isInverted) = (property, index, isInverted) }

        var component: Int { Int(property.rawValue) + index }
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

        func reading<Surface: Sendable>(in library: MaterialLibrary, from texel: @escaping @Sendable (Surface, material_property) -> material_texel) -> @Sendable (Surface) -> SIMD4<Float> {
            let parts = Array(OrderedDictionary(grouping: packing.enumerated()) { row in row.element.property })
            return { surface in
                parts.reduce(into: SIMD4<Float>.zero) { held, part in
                    let value = library.values(part.key, of: texel(surface, part.key))
                    part.value.forEach { place, lane in held[place] = value[lane.index] }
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

    var sources: OrderedSet<material_property> { OrderedSet(properties.map(source)) }

    fileprivate var isRaised: Bool { holds(.height, 0..<1) && !holds(.coat_height, 0..<1) }

    fileprivate func source(of property: material_property) -> material_property { property == .height && isRaised ? .coat_height : property }

    fileprivate func holds(_ property: material_property, _ lanes: Range<Int>) -> Bool {
        files.contains { file in file.lanes.contains { lane in lanes.contains(lane.component - Int(property.rawValue)) } }
    }

    func requireWhole(in library: MaterialLibrary) throws(RenderingError) {
        try RenderingError.require(!files.isEmpty && Set(files.map(\.suffix)).count == files.count, .repeated, at: name, stating: "A set needs files of distinct names")
        try files.forEach { file throws(RenderingError) in
            let isWhole = (1...4).contains(file.lanes.count) && file.lanes.allSatisfy { lane in library.properties[lane.property].map { channel in (0..<channel.lanes).contains(lane.index) } ?? false }
            try RenderingError.require(isWhole, .unfit, at: "\(name).\(file.suffix)", stating: "A file of a set holds one to four lanes of listed properties")
        }
    }
}

private enum TextureInverse {
    case color
    case facing(material_property)
    case width(material_property, hiding: material_property)
    case moment(material_property)

    func outputs(of supplied: Set<Int>) -> [TextureProfile.Lane] {
        let (ways, bands) = ((0..<2).filter(supplied.contains), (0..<3).filter(supplied.contains))
        func lanes(_ property: material_property, _ indices: [Int]) -> [TextureProfile.Lane] { indices.map { index in .init(property, index: index) } }
        return switch self {
        case .color: lanes(.base, bands.isEmpty ? [] : bands + [3]) + lanes(.conductor, bands) + lanes(.geometry_opacity, supplied.contains(3) ? [0] : [])
        case .facing(let slope): lanes(slope, supplied.contains(2) || ways.count == 2 ? ways : [])
        case .width(let roughness, _): lanes(roughness, supplied.contains(0) ? [0] : [])
        case .moment(let moment): lanes(moment, ways.count == 2 ? ways : [])
        }
    }

    func value(of output: TextureProfile.Lane, from held: SIMD4<Float>, beside texel: material_texel) -> Float {
        switch self {
        case .color where output.property == .geometry_opacity: return held.w
        case .color where output.property == .base && output.index == 3: return 1
        case .color where output.property == .base:
            let returned: SIMD3<Float> = SIMD3(material_exchange_returned(texel.surface))
            return held[output.index] / max(returned[output.index], 0.001)
        case .color: return held[output.index]
        case .facing:
            let (way, lying): (Float, Float) = (output.index == 0 ? -held.x : held.y, held.x * held.x + held.y * held.y)
            let outward: Float = held.z > 0 ? held.z : max(0, 1 - lying).squareRoot()
            return way / max(outward, 0.001)
        case .width(_, let variance):
            let square: Float = held.x * held.x
            let power: Float = square * square - texel[Int(variance.rawValue)]
            return max(0, power).squareRoot().squareRoot()
        case .moment:
            let turn: Float = 2 * held.y
            let way: Float = output.index == 0 ? cos(turn) : -sin(turn)
            return shading_surface_anisotropy_stretch(held.x) * way
        }
    }
}

private struct TextureReader: Sendable {
    struct Sample: Sendable {
        let file: Int
        let place: Int
        let lane: TextureProfile.Lane
        let step: Float
        let identity: (@Sendable (Float) -> Float)?

        func read(_ files: [SIMD4<Float>]) -> Float {
            let value = files[file][place]
            return identity?(value) ?? value
        }
    }

    private let initial: material_texel
    private let direct: [Sample]
    private let derived: [(inverse: TextureInverse, samples: [Sample], outputs: [TextureProfile.Lane])]
    private let isRaised: Bool

    init(_ samples: [Sample], beside constants: [Int: Float], isRaised: Bool) {
        let direct = samples.filter { sample in sample.lane.property.inverse == nil }
        let stated = Set(direct.map(\.lane.component)).union(constants.keys)
        derived = Dictionary(grouping: samples, by: \.lane.property).sorted { one, other in one.key.rawValue < other.key.rawValue }.compactMap { property, samples in
            property.inverse.flatMap { inverse in
                let outputs = inverse.outputs(of: Set(samples.map(\.lane.index))).filter { lane in !stated.contains(lane.component) }
                return outputs.isEmpty ? nil : (inverse, samples, outputs)
            }
        }
        initial = constants.reduce(into: material_texel_unformed()) { texel, row in texel[row.key] = row.value }
        (self.direct, self.isRaised) = (direct, isRaised)
    }

    func texel(from files: [SIMD4<Float>]) -> material_texel {
        let stated = direct.reduce(into: initial) { held, sample in held[sample.lane.component] = sample.read(files) }
        var texel = derived.reduce(into: stated) { held, group in
            let value = group.samples.reduce(into: SIMD4<Float>.zero) { value, sample in value[sample.lane.index] = files[sample.file][sample.place] }
            group.outputs.forEach { lane in held[lane.component] = group.inverse.value(of: lane, from: value, beside: held) }
        }
        texel.coat_height = isRaised ? texel.height : texel.coat_height
        return texel
    }
}

extension TextureProfile {
    struct Packing: Sendable {
        struct Projection: Sendable {
            let own: material_texel
            let seen: material_texel
        }

        struct Credit: Sendable {
            let channel: MaterialLibrary.Channel
            let gate: Int?
            let files: [String]
            let step: Float
            let isHeld: Bool
            let isOpen: Bool

            var whole: UInt8 { .max >> UInt8(UInt8.bitWidth - channel.lanes) }
            var lost: UInt8 { isHeld ? 0 : whole }

            fileprivate func lost(from texel: material_texel, to read: material_texel) -> UInt8 {
                let isShown =
                    switch channel.property {
                    case .coverage: true
                    case _ where !texel.isCovered: false
                    case .base: texel.surface.conductor.w < 1
                    default: gate.map { gate in texel[gate] > 0 } ?? true
                    }
                return channel.components.enumerated().reduce(0) { held, row in
                    let isRead = isShown || row.element == gate && texel.isCovered
                    let change: Float = abs(read[row.element] - texel[row.element])
                    let lane = UInt8(1) << UInt8(row.offset)
                    return isRead && !(change <= step) ? held | lane : held
                }
            }
        }

        let profile: TextureProfile
        let found: MaterialFindings
        let credits: [Credit]
        private let ranges: [[ClosedRange<Float>]]
        private let reads: [@Sendable (Projection) -> SIMD4<Float>]
        private let constants: [Int: Float]
        private let white: Float?
        private let folded: SIMD4<Float>?
        private let isJoined: Bool
        private let isRaised: Bool
        private let reader: TextureReader

        init(_ profile: TextureProfile, of found: MaterialFindings, fitting bounds: [material_property: MeasuredPicture.Bounds]) {
            let (library, lanes, mattering) = (found.library, profile.files.flatMap(\.lanes), found.mattering)
            let (isRaised, properties) = (profile.isRaised, profile.properties)
            self.isRaised = isRaised
            func owner(_ channel: MaterialLibrary.Channel) -> material_property { library.weights[channel.property]?.lane.property ?? channel.property }
            let layers: [material_property] = [.coat, .subsurface, .transmission, .fluorescence]
            let sunk = profile.holds(.color, 0..<3) ? Set(layers.filter { layer in !profile.holds(layer, 0..<4) && found.range(layer, lane: 3).upperBound > 0 }) : []
            let isJoined = lanes.contains { lane in lane.property == .joined_roughness || lane.property == .joined_direction }
            let luminance = Lane(.emission, index: 3).component
            let white = profile.holds(.emission, 0..<3) && !profile.holds(.emission, 3..<4) ? found.range(at: luminance).upperBound : nil
            ranges = profile.files.map { file in
                file.packing.map { lane in
                    let source = profile.source(of: lane.property)
                    return library.limits(of: lane) ?? bounds[source]?.range(lane.index) ?? found.range(source, lane: lane.index)
                }
            }

            let stated = Set(lanes.filter { lane in lane.property.inverse == nil }.map(\.component))
            let kept = library.independent.filter { channel in !sunk.contains(owner(channel)) && !(isJoined && owner(channel) == .haze && !properties.contains(channel.property)) }
            let uniform = Dictionary(kept.flatMap(\.components).compactMap { component in found.constant(at: component).map { value in (component, value) } }) { first, _ in first }
            let known = stated.union(uniform.keys)
            let blended = Dictionary(grouping: lanes, by: \.property).filter { property, _ in
                property.isOfBody && !sunk.isEmpty || mattering.contains { channel in library.reads(property, channel.property) && !known.isSuperset(of: channel.components) }
            }.flatMap { property, lanes -> [Lane] in
                let supplied = Set(lanes.map(\.index))
                return (property.inverse?.outputs(of: supplied) ?? []) + (property == .color && !supplied.isDisjoint(with: 0..<3) ? [Lane(.conductor_weight)] : [])
            }
            let replaced = stated.union(blended.map(\.component)).union(white == nil ? [] : [luminance])
            let constants = uniform.filter { component, _ in !replaced.contains(component) }

            let samples = profile.samples(in: ranges)
            let isCovered = isRaised && found.seen.contains(.covered)
            func shows(_ lane: Lane, _ channel: MaterialLibrary.Channel) -> Bool {
                switch (lane.property, channel.property) {
                case (.height, .coat_height): isRaised
                case (.height, .height): !isCovered
                case (.color, .geometry_opacity): lane.index == 3
                case (.color, _) where lane.index == 3: false
                case (let property, _): channel.components.contains(lane.component) || library.reads(property, channel.property) || property.isOfBody && sunk.contains(owner(channel))
                }
            }
            credits = mattering.map { channel in
                let shown = samples.filter { sample in shows(sample.lane, channel) }
                let files = Set(shown.map(\.file)).sorted().map { index in profile.files[index].suffix }
                let constant = channel.components.count { component in constants[component] != nil }
                let isHeld = !shown.isEmpty || constant > 0
                return Credit(
                    channel: channel, gate: library.weights[channel.property]?.lane.component, files: files, step: channel.property.isIdentity ? 0 : shown.map(\.step).max() ?? 0, isHeld: isHeld,
                    isOpen: isHeld && constant < channel.lanes)
            }
            reader = TextureReader(
                samples, beside: white.map { white in constants.merging([luminance: white]) { _, white in white } } ?? constants, isRaised: isRaised && constants[Lane(.coat_height).component] == nil)
            reads = profile.files.map { file in file.reading(in: library) { value, property in property.isProjected ? value.seen : value.own } }
            folded = sunk.isEmpty ? nil : SIMD4(layers.map { layer in sunk.contains(layer) ? 1 : 0 })
            (self.profile, self.found, self.constants, self.white, self.isJoined) = (profile, found, constants, white, isJoined)
        }

        var rows: UInt64 { profile.sources.rows | (folded == nil ? 0 : found.library.exchangedRows) }

        var creditedRows: UInt64 {
            let open = credits.filter(\.isOpen)
            let own = open.map(\.channel.property) + open.compactMap { credit in found.library.weights[credit.channel.property]?.lane.property }
            return open.isEmpty ? 0 : rows | own.rows | material_property.conductor.rows
        }

        func projected(_ texel: material_texel) -> Projection {
            var seen = texel
            seen.height = isRaised ? texel.coat_height : texel.height
            white.map { white in
                let light: Float = white > 0 ? texel.surface.emission.w / white : 0
                seen.surface.emission *= SIMD4(light, light, light, 1)
            }
            folded.map { folded in unsafe found.library.runtime.layers_fold(&seen, 1, folded, isJoined) }
            return Projection(own: texel, seen: seen)
        }

        func compare(_ texel: material_texel, losing lost: inout [UInt8]) {
            let seen = projected(texel)
            let files = zip(reads, ranges).map { read, ranges in
                ranges.enumerated().reduce(into: read(seen)) { held, row in held[row.offset] = min(max(held[row.offset], row.element.lowerBound), row.element.upperBound) }
            }
            let read = reader.texel(from: files)
            credits.indices.forEach { index in lost[index] |= credits[index].isOpen ? credits[index].lost(from: texel, to: read) : 0 }
        }

        func outcomes(in delivery: MaterialDelivery, losing lost: [UInt8]) -> [MaterialDelivery.Outcome] {
            zip(credits, lost).map { credit, lost in
                let rule = delivery.rule(for: credit.channel.property, in: found)
                let changed = (0..<credit.channel.lanes).filter { lane in lost & (UInt8(1) << UInt8(lane)) != 0 }.map { lane in "\(credit.channel.exchange).\(lane)" }
                let (fidelity, reason): (MaterialDelivery.Fidelity, String?) =
                    switch (lost, credit.isHeld) {
                    case (0, _): (.kept, nil)
                    case (_, true): (.approximated, rule.fidelity == .approximated ? rule.reason : "The files change \(changed.formatted())")
                    case (_, false): (.dropped, rule.fidelity == .dropped ? rule.reason : delivery.otherwise.reason)
                    }
                return .init(
                    property: credit.channel.property,
                    rule: .init(fidelity: fidelity, when: nil, as: credit.files.isEmpty ? nil : credit.files.formatted(), unit: rule.unit, extension: nil, conversion: rule.conversion, reason: reason))
            }
        }

        func pictures(named stem: String, over domain: MaterialProgram.Domain) throws(RenderingError) -> [(file: PictureFile, read: @Sendable (Projection) -> SIMD4<Float>)] {
            let shared = try found.fields(over: domain, white: white) { component in constants[component] != nil }
            return try profile.files.indices.map { index throws(RenderingError) in
                let file = profile.files[index]
                let names = file.lanes.map { lane in "\(found.library.properties[lane.property]?.exchange ?? "").\(lane.index)" }
                let layout = Row(suffix: file.suffix, channels: zip(file.lanes, names).map { lane, name in lane.isInverted ? "-\(name)" : name }, color: file.isColor, depth: file.depth)
                let bounds = zip(names, ranges[index]).map { name, range in ("material:\(name)", "[\(range.lowerBound), \(range.upperBound)]") }
                let text = shared + [("material:texture", try MaterialFindings.json(layout))] + bounds
                return (file: file.stored(as: "\(stem)_\(file.suffix).png", in: ranges[index], stating: text), read: reads[index])
            }
        }
    }

    private func samples(in ranges: [[ClosedRange<Float>]]) -> [TextureReader.Sample] {
        let named = files.enumerated().sorted { one, other in one.element.suffix.utf8.lexicographicallyPrecedes(other.element.suffix.utf8) }
        let ranked = named.flatMap { index, file in
            let output = file.stored(as: file.suffix, in: ranges[index])
            return file.lanes.enumerated().map { place, lane in
                let span = ranges[index][place].upperBound - ranges[index][place].lowerBound
                let identity: (@Sendable (Float) -> Float)? = lane.property.isIdentity ? { @Sendable value in output.identity(value, at: place) } : nil
                let rank: (Int, Int, Int) = (file.depth == .sixteen ? 0 : 1, file.isColor && place < 3 ? 1 : 0, lane.isInverted ? 1 : 0)
                return (rank: rank, sample: TextureReader.Sample(file: index, place: place, lane: lane, step: span / output.full, identity: identity))
            }
        }
        return ranked.sorted { one, other in one.rank < other.rank }.map(\.sample).uniqued(on: \.lane.component)
    }
}

extension TextureProfile {
    struct Row: Codable, Equatable {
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
        let isInverted = address.hasPrefix("-")
        let parts = address.dropFirst(isInverted ? 1 : 0).split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let channel = try channels.channel(parts.first ?? "")
        let index = parts.count < 2 ? 0 : Int(parts[1]).flatMap { index in (0..<channel.lanes).contains(index) ? index : nil }
        self.init(channel.property, index: try RenderingError.require(index, or: .refused(.init(.unknown, at: address, stating: "\(channel.name) has \(channel.lanes) lanes"))), isInverted: isInverted)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension material_property {
    var stored: Self {
        switch inverse {
        case .facing(let target)?, .moment(let target)?, .width(let target, _)?: target
        case .color?, nil: self
        }
    }

    fileprivate var inverse: TextureInverse? {
        switch self {
        case .color: .color
        case .geometry_normal: .facing(.slope)
        case .geometry_coat_normal: .facing(.coat_slope)
        case .resolved_roughness, .joined_roughness: .width(.specular_roughness, hiding: .slope_variance)
        case .haze_resolved_roughness: .width(.haze_roughness, hiding: .slope_variance)
        case .coat_resolved_roughness: .width(.coat_roughness, hiding: .coat_slope_variance)
        case .direction, .joined_direction: .moment(.anisotropy)
        case .haze_direction: .moment(.haze_anisotropy)
        case .coat_direction: .moment(.coat_anisotropy)
        default: nil
        }
    }

    fileprivate var isOfBody: Bool { [.color, .geometry_normal, .resolved_roughness, .direction, .joined_roughness, .joined_direction].contains(self) }
    fileprivate var isProjected: Bool { isOfBody || self == .height || self == .emission }
}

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

    func reads(_ derived: material_property, _ source: material_property) -> Bool { (properties[derived]?.listed.sources ?? []).contains { name in channels[name]?.property == source } }

    func limits(of lane: TextureProfile.Lane) -> ClosedRange<Float>? {
        properties[lane.property].flatMap { channel in
            switch lane.property.inverse {
            case .moment? where lane.index == 0: 0...1
            case _ where channel.isColor && (lane.index < 3 || channel.isBounded): 0...1
            case _: channel.isBounded ? channel.limits : nil
            }
        }
    }

    private func files(of channel: Channel, named name: String) -> [TextureProfile.File] {
        let lanes = (0..<channel.lanes).map { lane in TextureProfile.Lane(channel.property, index: lane) }
        let single = channels.values.first { other in other.lanes == 1 && other.property.rawValue == channel.property.rawValue + 3 }
        let weight = single.map(\.exchange) ?? channel.listed.inputs.dropFirst().first ?? "\(channel.exchange)_weight"
        let last: TextureProfile.Lane? = channel.isColor ? lanes.dropFirst(3).first.map { own in single.map { single in TextureProfile.Lane(single.property) } ?? own } : nil
        return switch last {
        case let last?: [TextureProfile.File(name, Array(lanes.prefix(3)), isColor: true, depth: .sixteen), TextureProfile.File(weight, [last], depth: .sixteen)]
        case nil: [TextureProfile.File(name, lanes, isColor: channel.isColor, depth: .sixteen)]
        }
    }
}
