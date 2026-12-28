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

    func found(_ names: [String]) -> [(kind: Kind?, material: String, resolution: Int)] {
        let read = names.map(Name.init)
        let following = read.reduce(into: [String: Set<String>]()) { held, name in
            (0..<name.words.count).dropFirst().filter(name.isWord).forEach { end in held[name.joined(0..<end), default: []].insert(name.joined(end..<end + 1)) }
        }
        return read.map { name in
            func parts(_ end: Int) -> Bool { name.isWord(end) && following[name.joined(0..<end)]?.subtracting([name.joined(end..<end + 1)]).isEmpty == false }
            let spans = name.words.indices.flatMap { first in (first + 1...name.words.count).map { end in first..<end } }
            let ranked = spans.sorted { one, other in (one.upperBound, one.count) > (other.upperBound, other.count) }
            let found = ranked.lazy.compactMap { span -> (kind: Kind, span: Range<Int>)? in
                kind(span, of: name).flatMap { kind in
                    let isPacked = Set(kind.file.lanes.map(\.property)).count > 1
                    return span.lowerBound == 0 && parts(span.count) || isPacked && span.dropFirst().contains(where: parts) ? nil : (kind, span)
                }
            }.first
            let before = found.map { _, span in Name.bare(name.text[..<name.words[span.lowerBound].lowerBound]) } ?? Name.bare(name.text)
            let after = found.flatMap { _, span in span.upperBound < name.words.count ? Name.bare(name.text[name.words[span.upperBound].lowerBound...]) : nil } ?? ""
            return (found?.kind, before.isEmpty ? after : before, name.resolution)
        }
    }

    private func kind(_ span: Range<Int>, of name: Name) -> Kind? {
        let (text, word) = (name.joined(span), name.words[span.lowerBound])
        return switch (text.count, name.isAlone(word)) {
        case (1, true): Name.bare(name.text[word.upperBound...]).isEmpty ? kinds[text] : nil
        case (1, false): nil
        case (_, let isAlone):
            kinds[text] ?? (text.count > 4 && text.hasSuffix("map") ? kinds[String(text.dropLast(3))] : nil)
                ?? (span.count == 1 && (isAlone || name.text[word].allSatisfy(\.isUppercase)) ? packed(text) : nil)
        }
    }

    private func packed(_ text: String) -> Kind? {
        func lanes(_ rest: Substring) -> [TextureProfile.Lane]? {
            rest.isEmpty ? [] : letters.first { row in rest.hasPrefix(row.spelled) }.flatMap { row in lanes(rest.dropFirst(row.spelled.count)).map { following in [row.lane] + following } }
        }
        let kind = Kind(file: TextureProfile.File(text, lanes(text[...]) ?? []))
        let isWhole = (3...4).contains(kind.file.lanes.count) && kind.lanes.count == kind.file.lanes.count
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
