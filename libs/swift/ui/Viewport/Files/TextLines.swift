internal import Algorithms
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct TextLines: Sendable {
    private static let step = 1 << 22

    private let data: Data
    let chunks: [Range<Int>]

    init(_ data: Data) {
        let starts = unsafe data.withUnsafeBytes { bytes in
            stride(from: Self.step, to: bytes.count, by: Self.step).map { place in unsafe TextLine(bytes: bytes, at: place).end + 1 }.filter { start in start < bytes.count }
        }
        self.data = data
        chunks = ([0] + starts.uniqued() + [data.count]).adjacentPairs().map { start, end in start..<end }
    }

    func read<State>(_ chunk: Range<Int>, into state: State, _ take: (inout State, inout TextLine) -> Void) -> State {
        unsafe data.withUnsafeBytes { bytes in
            let lines = sequence(state: chunk.lowerBound) { start -> TextLine? in
                let line = unsafe start < chunk.upperBound ? TextLine(bytes: bytes, at: start) : nil
                start = (line?.end ?? start) + 1
                return line
            }
            return lines.reduce(into: state) { state, line in
                var line = line
                take(&state, &line)
            }
        }
    }
}

struct TextKey: Equatable, ExpressibleByStringLiteral {
    private let letters: UInt64

    @unsafe fileprivate init(_ word: Slice<UnsafeRawBufferPointer>) { letters = unsafe word.prefix(8).reduce(0) { held, letter in held << 8 | UInt64(letter) } }

    init(stringLiteral text: StaticString) { letters = text.withUTF8Buffer { letters in unsafe letters.prefix(8).reduce(0) { held, letter in held << 8 | UInt64(letter) } } }
}

@safe struct TextLine {
    private static let powers = Array(sequence(first: 1.0) { power in power * 10 }.prefix(19))
    private static let mostExact: UInt64 = 1 << 53

    private let bytes: UnsafeRawBufferPointer
    private var at: Int
    let end: Int

    @unsafe fileprivate init(bytes: UnsafeRawBufferPointer, at start: Int) {
        func ending(from place: Int) -> Int { unsafe place < bytes.count ? bytes[place...].firstIndex(of: UInt8(ascii: "\n")) ?? bytes.count : bytes.count }
        func goesOn(_ end: Int) -> Bool {
            let last = unsafe bytes[start..<end].last { letter in letter != UInt8(ascii: "\r") }
            return end < bytes.count && last == UInt8(ascii: "\\")
        }
        let ends = sequence(first: ending(from: start)) { end in goesOn(end) ? ending(from: end + 1) : nil }
        unsafe (self.bytes, at, end) = (bytes, start, ends.reduce(start) { _, end in end })
    }

    // --- [WORDS]

    private static func parts(_ letter: UInt8) -> Bool { letter <= UInt8(ascii: " ") || letter == UInt8(ascii: "\\") }

    private static func isDigit(_ letter: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(letter) }

    private mutating func word() -> Range<Int>? {
        let start = unsafe bytes[at..<end].firstIndex { letter in !Self.parts(letter) } ?? end
        at = unsafe bytes[start..<end].firstIndex(where: Self.parts) ?? end
        return start < at ? start..<at : nil
    }

    mutating func key() -> TextKey? { word().map { word in unsafe TextKey(bytes[word]) } }

    mutating func rest() -> String {
        defer { at = end }
        return unsafe String(decoding: bytes[at..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // --- [NUMBERS]

    private func letter(at place: Int, before end: Int) -> UInt8 { unsafe place < end ? bytes[place] : 0 }

    private func digits(from start: Int, before end: Int) -> Range<Int> { unsafe start..<(bytes[start..<end].firstIndex { letter in !Self.isDigit(letter) } ?? end) }

    private func value(of digits: Range<Int>, after held: UInt64 = 0) -> UInt64 { unsafe bytes[digits].reduce(held) { held, digit in 10 * held + UInt64(digit - UInt8(ascii: "0")) } }

    mutating func number() -> Double? {
        word().map { word in
            let first = letter(at: word.lowerBound, before: word.upperBound)
            let start = word.lowerBound + (first == UInt8(ascii: "-") || first == UInt8(ascii: "+") ? 1 : 0)
            let whole = digits(from: start, before: word.upperBound)
            let hasPoint = letter(at: whole.upperBound, before: word.upperBound) == UInt8(ascii: ".")
            let fraction = digits(from: whole.upperBound + (hasPoint ? 1 : 0), before: word.upperBound)
            let isShort = fraction.upperBound == word.upperBound && (1..<Self.powers.count).contains(whole.count + fraction.count)
            let held = isShort ? value(of: fraction, after: value(of: whole)) : .max
            let size = held < Self.mostExact ? Double(held) / Self.powers[fraction.count] : nil
            let stated = size.map { size in first == UInt8(ascii: "-") ? -size : size }
            return unsafe stated ?? Double(String(decoding: bytes[word], as: UTF8.self)) ?? .nan
        }
    }

    mutating func place() -> SIMD3<Double> { SIMD3(number() ?? .nan, number() ?? .nan, number() ?? .nan) }

    mutating func numbers() -> SIMD3<Int>? {
        word().map { word in
            let read = unsafe bytes[word].reduce(into: (lanes: SIMD3<Int>.zero, lane: 0, sign: 1)) { held, letter in
                switch letter {
                case UInt8(ascii: "0")...UInt8(ascii: "9") where held.lane < 3 && abs(held.lanes[held.lane]) < Int(UInt32.max):
                    held.lanes[held.lane] = 10 * held.lanes[held.lane] + held.sign * Int(letter - UInt8(ascii: "0"))
                case UInt8(ascii: "-"): held.sign = -1
                case UInt8(ascii: "/"): (held.lane, held.sign) = (held.lane + 1, 1)
                case _: (held.lanes[0], held.lane) = (0, 3)
                }
            }
            return read.lanes
        }
    }
}
