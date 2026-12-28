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

public struct TextureNames: Sendable {
    struct Kind: Sendable {
        var file: TextureProfile.File
        var isFacingAssumed = false

        var lanes: Set<[Int]> { Set(file.lanes.map { lane in [Int(lane.property.rawValue), lane.index] }) }
    }

    private struct Name {
        nonisolated(unsafe) private static let word = /\p{Lu}+(?!\p{Ll})|\p{Lu}?\p{Ll}+|\d+/
        nonisolated(unsafe) private static let size = /(?i)(?:[\s_.\-]*(?:\d{1,2}k|jpe?g|png|exr|tiff?|tga|\d{1,2}bit))+$/

        let text: String
        let words: [Range<String.Index>]

        init(_ text: String) { (self.text, words) = unsafe (text, text.matches(of: Self.word).map(\.range)) }

        static func bare(_ text: some StringProtocol) -> String {
            let edges = CharacterSet(charactersIn: " _-.")
            return unsafe text.trimmingCharacters(in: edges).replacing(size, with: "").trimmingCharacters(in: edges)
        }

        func joined(_ range: Range<Int>) -> String { words[range].map { word in text[word] }.joined().lowercased() }

        func isAlone(_ word: Range<String.Index>) -> Bool {
            let (before, after) = (text[..<word.lowerBound].last, text[word.upperBound...].first)
            return ![before, after].contains { letter in letter?.isLetter == true || letter?.isNumber == true }
        }

        func isWord(_ index: Int) -> Bool { index < words.count && text[words[index]].first?.isLetter == true }

        var resolution: Int { zip(words, words.dropFirst()).first { _, next in text[next].lowercased() == "k" }.flatMap { count, _ in Int(text[count]) } ?? 0 }
    }

    private let kinds: [String: Kind]
    private let letters: [(spelled: String, lane: TextureProfile.Lane)]

    // --- [RECOGNITION]

    func found(_ names: [String], stated: [Kind?]) -> [(kind: Kind?, material: String, resolution: Int)] {
        let read = names.map(Name.init)
        let following = read.reduce(into: [String: Set<String>]()) { held, name in
            (0..<name.words.count).dropFirst().filter(name.isWord).forEach { end in held[name.joined(0..<end), default: []].insert(name.joined(end..<end + 1)) }
        }
        let guesses = read.map { name in guess(name, among: following) }
        let sets = Dictionary(grouping: guesses.indices) { index in guesses[index].material.lowercased() }.mapValues { rows -> (isPaired: Bool, isSpelled: Bool) in
            let told = rows.compactMap { index in stated[index] ?? guesses[index].kind }.flatMap(\.file.lanes).map(\.property)
            let isPaired = told.contains(.geometry_normal) && told.contains { property in property == .color || property == .base }
            return (isPaired, isPaired || rows.contains { index in stated[index] != nil || guesses[index].kind != nil && guesses[index].letters == 0 })
        }
        return zip(read, guesses).map { name, guess in
            let (isPaired, isSpelled) = sets[guess.material.lowercased()] ?? (false, false)
            let isTold = guess.letters == 0 || (guess.letters == 1 ? isPaired : isSpelled)
            return isTold ? (guess.kind, guess.material, name.resolution) : (nil, Name.bare(name.text), name.resolution)
        }
    }

    private func guess(_ name: Name, among following: [String: Set<String>]) -> (kind: Kind?, letters: Int, material: String) {
        func parts(_ end: Int) -> Bool { name.isWord(end) && following[name.joined(0..<end)]?.subtracting([name.joined(end..<end + 1)]).isEmpty == false }
        let spans = name.words.indices.flatMap { first in (first + 1...name.words.count).map { end in first..<end } }
        let ranked = spans.sorted { one, other in (one.upperBound, one.count) > (other.upperBound, other.count) }
        let found = ranked.lazy.compactMap { span -> (kind: Kind, letters: Int, span: Range<Int>)? in
            kind(span, of: name).flatMap { kind, letters in
                let isPacked = Set(kind.file.lanes.map(\.property)).count > 1
                return span.lowerBound == 0 && parts(span.count) || isPacked && span.dropFirst().contains(where: parts) ? nil : (kind, letters, span)
            }
        }.first
        let before = found.map { found in Name.bare(name.text[..<name.words[found.span.lowerBound].lowerBound]) } ?? Name.bare(name.text)
        let after = found.flatMap { found in found.span.upperBound < name.words.count ? Name.bare(name.text[name.words[found.span.upperBound].lowerBound...]) : nil } ?? ""
        return (found?.kind, found?.letters ?? 0, before.isEmpty ? after : before)
    }

    private func kind(_ span: Range<Int>, of name: Name) -> (kind: Kind, letters: Int)? {
        let (text, word) = (name.joined(span), name.words[span.lowerBound])
        let isCapital = name.text[word].allSatisfy(\.isUppercase)
        func told(_ kind: Kind?, by letters: Int) -> (kind: Kind, letters: Int)? { kind.map { kind in (kind, letters) } }
        return switch (text.count, name.isAlone(word)) {
        case (1, true): Name.bare(name.text[word.upperBound...]).isEmpty ? told(kinds[text], by: 1) : nil
        case (1, false): nil
        case (_, let isAlone):
            told(kinds[text] ?? (text.count > 4 && text.hasSuffix("map") ? kinds[String(text.dropLast(3))] : nil), by: 0)
                ?? (span.count == 1 && (isAlone || isCapital) ? told(packed(text), by: isCapital ? 0 : text.count) : nil)
        }
    }

    private func packed(_ text: String) -> Kind? {
        let lanes = sequence(state: text[...]) { rest in
            letters.first { row in rest.hasPrefix(row.spelled) }.map { row in
                rest = rest.dropFirst(row.spelled.count)
                return row
            }
        }
        let read = Array(lanes)
        let kind = Kind(file: TextureProfile.File(text, read.map { row in row.lane }))
        let isWhole = read.reduce(0) { held, row in held + row.spelled.count } == text.count && (3...4).contains(read.count) && kind.lanes.count == read.count
        return isWhole && kind.file.lanes.contains { lane in lane.property == .joined_roughness } ? kind : nil
    }
}

// --- [LISTING] -------------------------------------------------------------------------

extension TextureNames {
    fileprivate struct Row: Decodable {
        let names: [String]
        let final_letters: [String]?
        let channels: [String]
        let color: Bool?
        let assumed: [String]?
    }

    init(in listings: [TextureProfile.Listing], naming channels: OrderedDictionary<String, MaterialLibrary.Channel>) throws(RenderingError) {
        let rows = listings.lazy.compactMap(\.file_names).first ?? [:]
        let named = try rows.sorted { one, other in one.key < other.key }.map { _, row throws(RenderingError) in
            let lanes = try row.channels.map { address throws(RenderingError) in try TextureProfile.Lane(address, naming: channels) }
            let kind = Kind(file: TextureProfile.File(row.names[0], lanes, isColor: row.color ?? false), isFacingAssumed: row.assumed?.isEmpty == false)
            return (row.names + (row.final_letters ?? [])).map { name in (name.replacing("_", with: "").lowercased(), kind) }
        }
        let packed = try (listings.lazy.compactMap(\.packed_letters).first ?? [:]).map { letter, address throws(RenderingError) in
            (spelled: letter, lane: try TextureProfile.Lane(address, naming: channels))
        }
        let exchanged = channels.values.map { channel in
            let lanes = (0..<min(channel.lanes, 3)).map { lane in TextureProfile.Lane(channel.property, index: lane) }
            return (channel.exchange.replacing("_", with: "").lowercased(), Kind(file: TextureProfile.File(channel.exchange, lanes, isColor: channel.isColor)))
        }
        (kinds, letters) = (Dictionary(named.flatMap(\.self) + exchanged) { first, _ in first }, packed.sorted { one, other in one.spelled.count > other.spelled.count })
    }
}

extension TextureProfile {
    fileprivate struct Row: Decodable {
        let suffix: String
        let channels: [String]
        let color: Bool?
        let depth: File.Depth?
    }

    struct Listing: Decodable {
        fileprivate let profiles: [String: [Row]]?
        fileprivate let file_names: [String: TextureNames.Row]?
        fileprivate let packed_letters: [String: String]?
    }

    static func stated(_ text: String, naming channels: OrderedDictionary<String, MaterialLibrary.Channel>) throws(RenderingError) -> File {
        let row = try RenderingError.bridging(as: { _ in .unreadable(nil, as: "a texture layout") }) { try JSONDecoder().decode(Row.self, from: Data(text.utf8)) }
        return File(row.suffix, try row.channels.map { address throws(RenderingError) in try Lane(address, naming: channels) }, isColor: row.color ?? false, depth: row.depth ?? .eight)
    }

    static func listed(in listings: [Listing], naming channels: OrderedDictionary<String, MaterialLibrary.Channel>) throws(RenderingError) -> OrderedDictionary<String, Self> {
        let stated = listings.lazy.compactMap(\.profiles).first ?? [:]
        let profiles = try stated.sorted { one, other in one.key < other.key }.map { name, rows throws(RenderingError) in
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

// --- [OPEN_PBR] ------------------------------------------------------------------------

extension MaterialLibrary {
    public var openPbr: TextureProfile {
        let taken: Set<material_property> = [.slope_variance, .slope_covariance, .coat_slope_variance, .coat_slope_covariance, .coat_thickness]
        let seen: [material_property: material_property] = [
            .specular_roughness: .resolved_roughness, .coat_roughness: .coat_resolved_roughness, .haze_roughness: .haze_resolved_roughness, .slope: .geometry_normal, .coat_slope: .geometry_coat_normal
        ]
        let listed = Dictionary(uniqueKeysWithValues: channels.values.map { channel in (channel.property, channel) })
        let files = (deliveries["open_pbr"]?.properties ?? []).filter { property in !taken.contains(property) }.flatMap { property -> [TextureProfile.File] in
            let shown = seen[property] ?? property
            let name = listed[property == .slope || property == .coat_slope ? shown : property]?.exchange ?? ""
            return listed[shown].map { channel in files(of: channel, named: name) } ?? []
        }
        return TextureProfile("OpenPBR", OrderedDictionary(files.map { file in (file.suffix, file) }) { first, _ in first }.values.elements)
    }

    private func files(of channel: Channel, named name: String) -> [TextureProfile.File] {
        let lanes = (0..<channel.lanes).map { lane in TextureProfile.Lane(channel.property, index: lane) }
        let single = channels.values.first { other in other.lanes == 1 && other.property.rawValue == channel.property.rawValue + 3 }
        let weight = single.map(\.exchange) ?? (channel.property == .emission ? "emission_luminance" : "\(name.replacing("_color", with: ""))_weight")
        return channel.isColor && channel.lanes == 4
            ? [TextureProfile.File(name, Array(lanes.prefix(3)), isColor: true, depth: .sixteen), TextureProfile.File(weight, [single.map { single in TextureProfile.Lane(single.property) } ?? lanes[3]], depth: .sixteen)]
            : [TextureProfile.File(name, lanes, isColor: channel.isColor, depth: .sixteen)]
    }
}
