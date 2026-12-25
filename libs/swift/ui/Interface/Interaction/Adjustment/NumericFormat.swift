public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NumericFormatStyle: FormatStyle, RegexComponent where FormatInput == Double, FormatOutput == String, RegexOutput == Double {
    func precision(_ precision: NumberFormatStyleConfiguration.Precision) -> Self
}

extension FloatingPointFormatStyle<Double>: NumericFormatStyle {}
extension FloatingPointFormatStyle<Double>.Percent: NumericFormatStyle {}
extension FloatingPointFormatStyle<Double>.Currency: NumericFormatStyle {}

private struct Calculation {
    private struct Group {
        var total = 0.0
        var term = 1.0
        var divides = false

        var result: Double { total + term }
    }

    static let longestNumber = 400

    private var groups = [Group()]
    private var expectsValue = true

    static func result(of text: String, reading number: @escaping (Substring) -> (value: Double, end: String.Index)?) -> Double? {
        var calculation = Self()
        let steps = sequence(first: text[...]) { rest in calculation.read(rest, number: number).flatMap { next in next.startIndex > rest.startIndex ? next : nil } }
        let rest = steps.reduce(text[...]) { _, rest in rest }
        return rest.isEmpty && !calculation.expectsValue && calculation.groups.count == 1 ? calculation.groups.first?.result : nil
    }

    private mutating func read(_ text: Substring, number: (Substring) -> (value: Double, end: String.Index)?) -> Substring? {
        let current = groups.count - 1
        switch (expectsValue ? number(text) : nil, expectsValue, text.first) {
        case (let read?, _, _):
            take(read.value)
            return text[read.end...]
        case (nil, _, let symbol?) where symbol.isWhitespace: break
        case (nil, true, "("): groups.append(Group())
        case (nil, true, "-"), (nil, true, "−"): groups[current].term.negate()
        case (nil, false, ")") where current > 0: take(groups.removeLast().result)
        case (nil, false, let symbol?) where "*×/÷".contains(symbol): (groups[current].divides, expectsValue) = ("/÷".contains(symbol), true)
        case (nil, false, let symbol?) where "+-−".contains(symbol): (groups[current], expectsValue) = (Group(total: groups[current].result, term: symbol == "+" ? 1 : -1), true)
        default: return nil
        }
        return text.dropFirst()
    }

    private mutating func take(_ value: Double) {
        let current = groups.count - 1
        groups[current].term = groups[current].divides ? groups[current].term / value : groups[current].term * value
        expectsValue = false
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NumericFormatStyle {
    func number(in text: String, locale: Locale) -> Double? {
        let (style, plain) = (self.locale(locale), FloatingPointFormatStyle<Double>(locale: locale))
        let one = style.format(1).firstMatch(of: plain)?.output ?? 1
        let result = Calculation.result(of: text) { rest in
            let bytes = rest.utf8.prefix(Calculation.longestNumber)
            let nested = bytes.dropFirst().firstIndex(of: UInt8(ascii: "(")) ?? bytes.endIndex
            let start = String(decoding: bytes[..<nested], as: UTF8.self)
            let read: (Double, String.Index)? =
                switch start.contains(where: \.isNumber) {
                case true: start.prefixMatch(of: style).map { ($0.output * one, $0.range.upperBound) } ?? start.prefixMatch(of: plain).map { ($0.output, $0.range.upperBound) }
                case false: nil
                }
            return read.map { value, end in (value: value, end: rest.utf8.index(rest.startIndex, offsetBy: start.utf8.distance(from: start.startIndex, to: end))) }
        }
        return result.map { $0 / one }.flatMap { $0.isFinite ? $0 : nil }
    }

    func text(_ value: Double, on scale: NumericScale, locale: Locale) -> String {
        let style = self.locale(locale)
        let value = scale.clamp(value)
        let text = style.format(value)
        let neighbors = [-1, 1].map { scale.advance(value, by: $0) }
        return neighbors.allSatisfy { $0 == value || style.format($0) != text } ? text : style.precision(.fractionLength(0...scale.fractionDigits)).format(value)
    }
}
