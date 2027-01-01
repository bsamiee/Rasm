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
        public var look: MaterialLook? = nil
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
        public let look: MaterialLook?
        public let distance: Float?
        package let search: MaterialSearch

        public var id: Origin { origin }
    }

    @safe public final class Matches: RandomAccessCollection, Sendable {
        private let search: MaterialSearch
        private let handle: material_matches
        public let words: [Word]
        public let endIndex: Int

        @unsafe fileprivate init(_ handle: material_matches, of search: MaterialSearch) {
            let list = unsafe search.library.runtime.matches_read(handle)
            words = unsafe UnsafeBufferPointer(start: list.words, count: list.word_count).map { word in unsafe Word(text: String(cString: word.text), weight: word.weight) }
            endIndex = unsafe list.count
            self.search = search
            unsafe self.handle = handle
        }

        deinit {
            unsafe search.library.runtime.matches_destroy(handle)
            extendLifetime(search)
        }

        public var startIndex: Int { 0 }

        private var records: UnsafeBufferPointer<material_search_match> { unsafe UnsafeBufferPointer(start: search.library.runtime.matches_read(handle).matches, count: endIndex) }

        public subscript(position: Int) -> Match {
            precondition(indices.contains(position))
            defer { extendLifetime(self) }
            return unsafe Match(records[position], answering: words.count, in: search)
        }

        public func firstIndex(of origin: Origin) -> Int? {
            defer { extendLifetime(self) }
            return unsafe records.firstIndex { record in unsafe Origin(record) == origin }
        }

        fileprivate func ranked(by likeness: material_likeness, keeping share: Float) throws(RenderingError) -> Matches {
            let (arena, runtime) = (RecordArena(), search.library.runtime)
            defer { extendLifetime((self, arena)) }
            let seen = unsafe records.map { record in unsafe search.looks[Origin(record)].flatMap { look in unsafe arena.stored(look.appearance.record) } }
            return try unsafe Matches(runtime.made { ranked, error in unsafe runtime.matches_rank(handle, arena.copy(seen), arena.value(likeness), share, ranked, error) }, of: search)
        }
    }

    public let library: MaterialLibrary
    private let handle: material_search
    private let directories: [URL?]
    fileprivate let looks: [Origin: MaterialLook]

    public init(of library: MaterialLibrary, beside entries: [Entry] = [], looks file: URL? = nil) throws(RenderingError) {
        let arena = RecordArena()
        defer { extendLifetime((library, arena)) }
        let records = unsafe entries.map { entry in
            unsafe material_search_entry(
                name: arena.text(entry.name), terms: arena.buffer(entry.terms.map { term in unsafe arena.text(term) }), term_count: entry.terms.count,
                text: entry.design.map { design in unsafe arena.text(design) })
        }
        let own: [(Origin, MaterialLook)] = entries.enumerated().compactMap { index, entry in entry.look.map { look in (Origin.entry(index), look) } }
        looks = try (file.map(MaterialLook.listed) ?? [:]).merging(own) { _, look in look }
        let made = try unsafe library.runtime.made { search, error in unsafe library.runtime.search_create(library.handle, arena.buffer(records), records.count, search, error) }
        self.library = library
        directories = entries.map(\.directory)
        unsafe handle = made
    }

    deinit {
        unsafe library.runtime.search_destroy(handle)
        extendLifetime(library)
    }

    public var comparesLooks: Bool { !looks.isEmpty }

    public func matches(_ text: String = "", like likeness: material_likeness? = nil, keeping share: Float = 0.45) throws(RenderingError) -> Matches {
        defer { extendLifetime(self) }
        let least = likeness == nil ? share : 0
        let found = try unsafe library.runtime.made { matches, error in unsafe library.runtime.search_find(handle, text, text.utf8.count, least, matches, error) }
        let answered = unsafe Matches(found, of: self)
        return switch likeness {
        case let likeness?: try answered.ranked(by: likeness, keeping: share)
        case nil: answered
        }
    }

    public func design(of match: Match) throws(RenderingError) -> MaterialDesign? {
        try RenderingError.require(match.search === self, .parameters)
        let directory: URL? =
            switch match.origin {
            case .entry(let index) where directories.indices.contains(index): directories[index]
            case .entry: throw .unmet(.parameters)
            case .look, .chain: nil
            }
        return try match.design.map { text throws(RenderingError) in try MaterialDesign(text, in: library, relativeTo: directory) }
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

extension MaterialSearch.Origin {
    fileprivate init(_ record: material_search_match) {
        let (name, preset) = unsafe (record.record.map { text in unsafe String(cString: text) }, record.preset.map { text in unsafe String(cString: text) })
        self =
            switch (name, preset) {
            case (let stage?, let preset?): .look(stage: stage, preset: preset)
            case (let chain?, nil): .chain(chain)
            case (nil, _): unsafe .entry(Int(record.entry) - 1)
            }
    }
}

extension MaterialSearch.Match {
    fileprivate init(_ record: material_search_match, answering words: Int, in search: MaterialSearch) {
        origin = unsafe MaterialSearch.Origin(record)
        (self.search, look) = (search, search.looks[origin])
        title = unsafe String(cString: record.title)
        design = unsafe record.text.map { text in unsafe String(cString: text) }
        source = unsafe record.source.map { text in unsafe String(cString: text) }
        answers = unsafe UnsafeBufferPointer(start: record.answers, count: words).enumerated().compactMap { word, answer in unsafe answer.kind == .none ? nil : MaterialSearch.Answer(answer, to: word)
        }
        width = unsafe record.width > 0 ? record.width : nil
        score = unsafe record.score
        distance = unsafe record.distance < 0 ? nil : record.distance
    }
}
