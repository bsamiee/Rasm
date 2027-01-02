public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NumericFormatStyle: FormatStyle, RegexComponent, Sendable where FormatInput == Double, FormatOutput == String, RegexOutput == Double {
    func precision(_ precision: NumberFormatStyleConfiguration.Precision) -> Self
}

extension NumericFormatStyle {
    func number(in text: String, locale: Locale) -> Double? {
        let (style, plain) = (self.locale(locale), FloatingPointFormatStyle<Double>(locale: locale))
        let one = style.format(1).firstMatch(of: plain)?.output ?? 1
        let result = Calculation.result(of: text) { rest in
            let bytes = rest.utf8.prefix(-Double.leastNonzeroMagnitude.exponent)
            let nested = bytes.dropFirst().firstIndex(of: UInt8(ascii: "(")) ?? bytes.endIndex
            let start = String(decoding: bytes[..<nested], as: UTF8.self)
            let digits = start.contains(where: \.isNumber) ? start : ""
            let read = digits.prefixMatch(of: style).map { ($0.output * one, $0.range.upperBound) } ?? digits.prefixMatch(of: plain).map { ($0.output, $0.range.upperBound) }
            return read.map { value, end in (value: value, end: rest.utf8.index(rest.startIndex, offsetBy: start.utf8.distance(from: start.startIndex, to: end))) }
        }
        return result.map { $0 / one }.flatMap { $0.isFinite ? $0 : nil }
    }

    func text(_ value: Double, on scale: NumericScale, locale: Locale) -> String {
        let style = self.locale(locale)
        let text = style.format(value)
        let neighbors = [-1, 1].compactMap { scale.neighbor(of: value, by: $0) }
        let overlaps = neighbors.contains { style.format($0) == text }
        let gap = neighbors.lazy.map { abs($0 - value) }.min() ?? scale.increment
        return overlaps ? style.precision(.fractionLength(0...scale.fractionDigits(for: gap))).format(value) : text
    }
}

private struct Calculation {
    private enum Expectation { case value, operation }
    private enum Operation { case multiply, divide }

    private struct Group {
        var total = 0.0
        var term = 1.0
        var operation = Operation.multiply

        var result: Double { total + term }
    }

    private var groups = [Group()]
    private var expects = Expectation.value

    static func result(of text: String, reading number: @escaping (Substring) -> (value: Double, end: String.Index)?) -> Double? {
        var calculation = Self()
        let steps = sequence(first: text[...]) { rest in calculation.read(rest, number: number).flatMap { next in next.startIndex > rest.startIndex ? next : nil } }
        let rest = steps.reduce(text[...]) { _, rest in rest }
        return rest.isEmpty && calculation.expects == .operation && calculation.groups.count == 1 ? calculation.groups.first?.result : nil
    }

    private mutating func read(_ text: Substring, number: (Substring) -> (value: Double, end: String.Index)?) -> Substring? {
        let current = groups.count - 1
        switch (expects, text.first) {
        case (_, let symbol?) where symbol.isWhitespace: return text.dropFirst()
        case (.value, "("): groups.append(Group())
        case (.value, _):
            switch number(text) {
            case let read?:
                take(read.value)
                return text[read.end...]
            case nil where text.first == "-" || text.first == "−": groups[current].term.negate()
            case nil: return nil
            }
        case (.operation, ")") where current > 0: take(groups.removeLast().result)
        case (.operation, "*"), (.operation, "×"): (groups[current].operation, expects) = (.multiply, .value)
        case (.operation, "/"), (.operation, "÷"): (groups[current].operation, expects) = (.divide, .value)
        case (.operation, "+"): (groups[current], expects) = (Group(total: groups[current].result), .value)
        case (.operation, "-"), (.operation, "−"): (groups[current], expects) = (Group(total: groups[current].result, term: -1), .value)
        case (.operation, _): return nil
        }
        return text.dropFirst()
    }

    private mutating func take(_ value: Double) {
        let current = groups.count - 1
        groups[current].term = groups[current].operation == .divide ? groups[current].term / value : groups[current].term * value
        expects = .operation
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FloatingPointFormatStyle<Double>: NumericFormatStyle {}
extension FloatingPointFormatStyle<Double>.Percent: NumericFormatStyle {}
extension FloatingPointFormatStyle<Double>.Currency: NumericFormatStyle {}
