public import Foundation
public import MaterialsLayout
internal import MemberwiseInit
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialSearch: Sendable {
    @MemberwiseInit(.public) public struct Entry: Sendable {
        @Init(label: "_") public var name: String
        public var terms: [String] = []
        public var design: String? = nil
        public var directory: URL? = nil
    }

    public struct Word: Hashable, Sendable {
        public let text: String
        public let weight: Double
    }

    public struct Answer: Hashable, Sendable {
        public let word: Int
        public let text: String
        public let place: String
        public let kind: material_answer_kind
        public let closeness: Float
        public let worth: Float
    }

    public enum Origin: Hashable, Sendable {
        case look(stage: String, preset: String)
        case chain(String)
        case entry(Int)
    }

    public struct Match: Identifiable, Sendable {
        public let origin: Origin
        public let title: String
        public let design: String?
        public let source: String?
        public let answers: [Answer]
        public let width: Float?
        public let score: Float

        public var id: Origin { origin }
    }

    @safe public final class Matches: RandomAccessCollection, Sendable {
        private let library: MaterialLibrary
        private let handle: material_matches
        public let words: [Word]
        public let endIndex: Int

        public var startIndex: Int { 0 }

        @unsafe fileprivate init(_ handle: material_matches, in library: MaterialLibrary) {
            let list = unsafe library.runtime.matches_read(handle)
            words = unsafe UnsafeBufferPointer(start: list.words, count: list.word_count).map { word in unsafe Word(text: String(cString: word.text), weight: word.weight) }
            endIndex = unsafe list.count
            self.library = library
            unsafe self.handle = handle
        }

        deinit { withExtendedLifetime(library) { unsafe library.runtime.matches_destroy(handle) } }

        public subscript(position: Int) -> Match {
            precondition(indices.contains(position))
            return withExtendedLifetime(self) { unsafe Match(UnsafeBufferPointer(start: library.runtime.matches_read(handle).matches, count: endIndex)[position], answering: words.count) }
        }
    }

    public let library: MaterialLibrary
    private let handle: material_search
    private let directories: [URL?]

    public init(of library: MaterialLibrary, beside entries: [Entry] = []) throws(RenderingError) {
        let arena = RecordArena()
        defer { withExtendedLifetime((library, arena)) {} }
        let records = unsafe entries.map { entry in
            unsafe material_search_entry(
                name: arena.copy(entry.name.utf8CString), terms: arena.buffer(entry.terms.map { term in unsafe arena.copy(term.utf8CString) }), term_count: entry.terms.count,
                text: entry.design.map { design in unsafe arena.copy(design.utf8CString) })
        }
        let made = try unsafe library.runtime.made { search, error in unsafe library.runtime.search_create(library.handle, arena.buffer(records), records.count, search, error) }
        self.library = library
        directories = entries.map(\.directory)
        unsafe handle = made
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.search_destroy(handle) } }

    public func matches(_ text: String, keeping share: Float = 0.45) throws(RenderingError) -> Matches {
        defer { withExtendedLifetime(self) {} }
        let found = try unsafe library.runtime.made { matches, error in unsafe library.runtime.search_find(handle, text, text.utf8.count, share, matches, error) }
        return unsafe Matches(found, in: library)
    }

    public func design(of match: Match) throws(RenderingError) -> MaterialDesign? {
        let directory: URL? =
            switch match.origin {
            case .entry(let index): directories.dropFirst(index).first ?? nil
            case .look, .chain: nil
            }
        return try match.design.map { text throws(RenderingError) in try MaterialDesign(text, in: library, relativeTo: directory) }
    }
}

// --- [READING] -------------------------------------------------------------------------

extension MaterialSearch.Match {
    fileprivate init(_ record: material_search_match, answering words: Int) {
        let (name, preset) = unsafe (record.record.map { text in unsafe String(cString: text) }, record.preset.map { text in unsafe String(cString: text) })
        origin =
            switch (name, preset) {
            case (let stage?, let preset?): .look(stage: stage, preset: preset)
            case (let chain?, nil): .chain(chain)
            case (nil, _): unsafe .entry(Int(record.entry) - 1)
            }
        title = unsafe String(cString: record.title)
        design = unsafe record.text.map { text in unsafe String(cString: text) }
        source = unsafe record.source.map { text in unsafe String(cString: text) }
        answers = unsafe UnsafeBufferPointer(start: record.answers, count: words).enumerated().compactMap { word, answer in
            unsafe answer.kind == .none ? nil : MaterialSearch.Answer(answer, to: word)
        }
        width = unsafe record.width > 0 ? record.width : nil
        score = unsafe record.score
    }
}

extension MaterialSearch.Answer {
    fileprivate init(_ record: material_answer, to word: Int) {
        self.word = word
        text = unsafe String(cString: record.text)
        place = unsafe String(cString: record.place)
        (kind, closeness, worth) = unsafe (record.kind, record.closeness, record.worth)
    }
}
