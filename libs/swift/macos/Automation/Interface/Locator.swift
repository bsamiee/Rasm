internal import AccessibilityControl
internal import Algorithms
public import AppKit
public import CasePaths
internal import Encoding
public import Foundation
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup public enum ElementReference: Codable, Hashable, Sendable {
    public struct Slot: Codable, Hashable, Sendable {
        let session: UUID
        let slot: Int
    }

    case control(Int)
    case bound(Slot)

    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        self =
            switch try value.decodeIfMatching(Int.self) {
            case let number?: .control(number)
            case nil: .bound(try value.decode(Slot.self))
            }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        switch self {
        case .control(let number): try number.encode(to: encoder)
        case .bound(let slot): try slot.encode(to: encoder)
        }
    }
}

public struct Locator: Codable, Hashable, Sendable {
    public enum Selector: Sendable {
        case identifier(String)
        case label(String)
        case sole
        case occurrence(Int)
    }

    struct PrivateNames: Sendable {
        static var account: [(name: String, owner: URL)] {
            let user = ApplicationSession.Account.current
            let home = URL(filePath: user.homedir, directoryHint: .isDirectory)
            return [home.lastPathComponent, user.username, user.fullName].map { name in (name, home) }
        }

        private let names: [(words: [Substring], owner: URL)]

        init(_ names: [(name: String, owner: URL)]) {
            self.names = names.map { name, owner in (name.comparableWords, owner) }.filter { name in !name.words.isEmpty }.sorted { first, second in first.words.count > second.words.count }
        }

        init(documents: some Sequence<URL>, account: [(name: String, owner: URL)]) {
            self.init(documents.filter(\.isFileURL).map { url in (url.deletingPathExtension().lastPathComponent, url) } + account)
        }

        func owner(in text: String) -> URL? {
            let shown = text.comparableWords
            return names.first { name in shown.contains(name.words) }?.owner
        }
    }

    struct Step: Codable, Hashable, Sendable {
        @CasePathable @dynamicMemberLookup enum Key: Codable, Hashable, Sendable {
            case attribute(name: String)
            case identifier(value: String)
            case document(type: String, url: URL?)
            case label(value: String)
            case sole
            case members
            indirect case offset(from: Step?, by: Int)

            static func document(at url: URL) -> Self { .document(type: (UTType(filenameExtension: url.pathExtension, conformingTo: .item) ?? .item).identifier, url: url) }

            static func label(folding text: String, withholding names: PrivateNames = PrivateNames([])) -> Self? {
                let folded = text.comparable.filter { character in !character.isWhitespace }
                return folded.first.map { _ in names.owner(in: text).map(document(at:)) ?? .label(value: folded) }
            }
        }

        enum Role: RawRepresentable, Codable, Hashable, Sendable {
            case element(NSAccessibility.Role)
            case pasteboard

            private static let pasteboardName = String(describing: NSPasteboard.self)

            init(rawValue: String) {
                self =
                    switch rawValue {
                    case Self.pasteboardName: .pasteboard
                    default: .element(NSAccessibility.Role(rawValue: rawValue))
                    }
            }

            var rawValue: String {
                switch self {
                case .element(let role): role.rawValue
                case .pasteboard: Self.pasteboardName
                }
            }
        }

        let role: Role
        let key: Key

        var stored: Self {
            let normalized: Key =
                switch key {
                case .document(let type, _): .document(type: type, url: nil)
                case .offset(let from, let by): .offset(from: from?.stored, by: by)
                case .attribute, .identifier, .label, .sole, .members: key
                }
            return Self(role: role, key: normalized)
        }

        static func distinguish(_ siblings: [(role: NSAccessibility.Role, keys: [Key])], reserved: Set<Self> = []) -> [Self] {
            let unique = Key.allCasePaths.reduce([Int: Self]()) { resolved, path in
                let open: [Self: Int?] = Dictionary(
                    siblings.indices.lazy.filter { resolved[$0] == nil }.compactMap { index in
                        siblings[index].keys.first { $0.case == path }.map { (Self(role: .element(siblings[index].role), key: $0), Int?.some(index)) }
                    }.filter { !reserved.contains($0.0) }
                ) { _, _ in nil }
                return resolved.merging(open.compactMap { step, index in index.map { ($0, step) } }) { first, _ in first }
            }
            let walks = siblings.indices.lazy.reductions((reference: Self?.none, offsets: [NSAccessibility.Role: Int]())) { walk, index in
                switch unique[index] {
                case let step?: return (step, [:])
                case nil:
                    let role = siblings[index].role
                    let first = walk.offsets[role, default: 0] + 1
                    let next = (first...).first { count in !reserved.contains(Self(role: .element(role), key: .offset(from: walk.reference, by: count))) } ?? first
                    return (walk.reference, walk.offsets.merging([role: next]) { _, updated in updated })
                }
            }
            return zip(siblings.indices, walks.dropFirst()).map { index, walk in
                unique[index] ?? Self(role: .element(siblings[index].role), key: .offset(from: walk.reference, by: walk.offsets[siblings[index].role, default: 0]))
            }
        }
    }

    private static let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    private static let decoder = JSONDecoder()

    let steps: [Step]

    public init() { steps = [] }

    init(steps: [Step]) { self.steps = steps }

    public init(text: String) throws(AutomationError) { self = try AutomationError.catching { try Self(steps: Self.decoder.decode([Step].self, from: Data(text.utf8))).stored } }

    public init(from decoder: any Decoder) throws(any Error) { try self.init(text: String(from: decoder)) }

    public var positional: Bool { steps.last?.key.offset != nil }

    var stored: Self { Self(steps: steps.map(\.stored)) }

    public func appending(_ role: NSAccessibility.Role, matching selector: Selector) throws(AutomationError) -> Self {
        let key: Step.Key =
            switch selector {
            case .identifier(let identifier): .identifier(value: identifier)
            case .label(let label):
                switch Step.Key.label(folding: label) {
                case let label?: label
                case nil: throw .invalidValue(.text(label))
                }
            case .sole: .sole
            case .occurrence(let index) where index > 0: .offset(from: nil, by: index)
            case .occurrence(let index): throw .invalidValue(.number(Double(index)))
            }
        return appending(Step(role: .element(role), key: key))
    }

    func appending(_ step: Step) -> Self { Self(steps: steps + CollectionOfOne(step)) }

    func nearest(in containers: some Sequence<Container>) -> Container? {
        containers.filter { container in steps.starts(with: container.locator.steps) }.max { first, second in first.locator.steps.count < second.locator.steps.count }
    }

    public func text() throws(AutomationError) -> String { try AutomationError.catching { String(decoding: try Self.encoder.encode(stored.steps), as: UTF8.self) } }

    public func encode(to encoder: any Encoder) throws(any Error) { try text().encode(to: encoder) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String {
    fileprivate var comparable: String { folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }

    fileprivate var comparableWords: [Substring] { comparable.split { character in !character.isLetter && !character.isNumber } }
}
