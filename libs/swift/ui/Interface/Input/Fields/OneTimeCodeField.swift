internal import AppKit
private import CasePathsCore
internal import Color
internal import CoreFoundation
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct OneTimeCodeFormat: Hashable, Sendable {
    public let length: Int
    public let allowed: CharacterSet
    public let placeholder: Character?

    public init(length: Int = 6, allowed: CharacterSet = CharacterSet(charactersIn: "0"..."9"), placeholder: Character? = nil) {
        (self.length, self.allowed, self.placeholder) = (max(1, length), allowed, placeholder)
    }

    public func normalized(_ candidate: String) -> String { String(candidate.lazy.filter { $0.unicodeScalars.allSatisfy(allowed.contains) }.prefix(length)) }

    func entry(_ typed: String, replacing text: String) -> (code: String, isComplete: Bool) {
        let code = normalized(typed)
        return (code, code.count == length && code != normalized(text))
    }
}

public struct OneTimeCodeField: View {
    public enum Presentation: Hashable, Sendable { case inline, segmented }

    private let title: LocalizedStringResource

    @Binding private var text: String

    private let format: OneTimeCodeFormat
    private let presentation: Presentation
    private let onComplete: (String) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.fieldValidation.traits.role) private var refusal

    @State private var entry = ""
    @State private var selection: TextSelection?
    @State private var width: CGFloat = 1

    @FocusState private var isFocused: Bool

    public init(
        _ title: LocalizedStringResource, text: Binding<String>, format: OneTimeCodeFormat = OneTimeCodeFormat(), presentation: Presentation = .segmented,
        onComplete: @escaping @MainActor (String) -> Void = { _ in }
    ) { (self.title, _text, self.format, self.presentation, self.onComplete) = (title, text, format, presentation, onComplete) }

    private var spacing: CGFloat { theme.field.codeCellSpacing?.nonnegativeFinite ?? theme.spacing.xxs }

    public var body: some View {
        let input = Binding(get: { entry }, set: receive)
        let field = TextField(text: input, selection: $selection) { Text(title) }.textContentType(.oneTimeCode).autocorrectionDisabled().writingToolsBehavior(.disabled).focused($isFocused)
        Group {
            switch presentation {
            case .inline: field.monospacedDigit().textFieldStyle(.framed)
            case .segmented:
                field.textFieldStyle(.plain).focusEffectDisabled().font(theme.typography.code).foregroundStyle(.clear).tint(.clear).padding(.vertical, theme.field.codeCellInset).overlay { cells }
                    .modifier(FieldCaption())
            }
        }.onChange(of: format.normalized(text), initial: true) { _, code in show(code, selecting: offsets) }
    }

    private var offsets: Range<Int> {
        let position = { (index: String.Index) in entry.distance(from: entry.startIndex, to: min(index, entry.endIndex)) }
        return switch selection?.indices {
        case .selection(let range)?: position(range.lowerBound)..<position(range.upperBound)
        case .multiSelection(let ranges)?: ranges.ranges.first.map { position($0.lowerBound)..<position($0.upperBound) } ?? entry.count..<entry.count
        case nil: entry.count..<entry.count
        @unknown default: entry.count..<entry.count
        }
    }

    private var cells: some View {
        let characters = Array(entry)
        let offsets = offsets
        let start = min(offsets.lowerBound, format.length - 1)
        let highlighted = isEnabled && isFocused ? start..<max(start + 1, offsets.upperBound) : 0..<0
        let shape = theme.surfaceShape(theme.field.corners)
        return HStack(spacing: spacing) {
            ForEach(0..<format.length, id: \.self) { index in
                let digit = characters.dropFirst(index).first
                let ink: SolvedColorScheme.Role = !isEnabled ? .disabled : digit != nil ? .primary : .muted
                let cellStyle: (fill: SolvedColorScheme.Role, border: SolvedColorScheme.Role, width: CGFloat) =
                    highlighted.contains(index) ? (.selected, refusal ?? .accent, theme.controls.validationBorderMultiplier) : (.surface, refusal ?? .borderSubtle, 1)
                Text(verbatim: (digit ?? format.placeholder).map(String.init) ?? " ").foregroundStyle(.theme(ink)).frame(maxWidth: .infinity, maxHeight: .infinity).background(
                    .theme(cellStyle.fill), in: shape
                ).hairlineBorder(.theme(cellStyle.border), in: shape, widthMultiplier: cellStyle.width)
            }
        }.font(theme.typography.code).monospacedDigit().environment(\.layoutDirection, .leftToRight).contentShape(.interaction, .rect).onGeometryChange(for: CGFloat.self, of: \.size.width) {
            measured in width = max(1, measured)
        }.onContact(isEnabled: isEnabled, changed: { select($0) }, ended: select).pointerStyle(.horizontalText).allowsHitTesting(isEnabled).accessibilityHidden(true)
    }

    private func receive(_ typed: String) {
        let composing = NSTextInputContext.isComposing
        let (code, isComplete) = composing ? (text, false) : format.entry(typed, replacing: text)
        $text.commit(code)
        let accepted = composing ? typed : format.normalized(text)
        let edited = typed.dropLast(zip(typed.reversed(), entry.reversed()).prefix { left, right in left == right }.count)
        let caret = format.normalized(String(edited)).count
        selection = typed == accepted ? selection : placed(caret..<caret, in: accepted)
        switch accepted {
        case code where isComplete:
            entry = code
            onComplete(code)
        default: entry = accepted
        }
    }

    private func placed(_ offsets: Range<Int>, in code: String) -> TextSelection {
        let position = { (offset: Int) in code.index(code.startIndex, offsetBy: min(offset, code.count)) }
        let (start, end) = (position(offsets.lowerBound), position(offsets.upperBound))
        return start == end ? TextSelection(insertionPoint: start) : TextSelection(range: start..<end)
    }

    private func show(_ code: String, selecting offsets: Range<Int>) {
        selection = entry == code ? selection : placed(offsets, in: code)
        entry = code
    }

    private func select(_ sample: Contact?) {
        let cell = { (x: CGFloat) in Int(exactly: ((x + spacing / 2) / (width + spacing) * CGFloat(format.length)).rounded(.down)).map { min(max(0, $0), format.length - 1) } ?? 0 }
        selection =
            sample.map { contact in
                let (start, end) = (cell(contact.start.x), cell(contact.location.x))
                let cells = min(start, end)..<(start == end ? start : max(start, end) + 1)
                return placed(contact.clickCount == 2 && start == end ? 0..<entry.count : cells, in: entry)
            } ?? selection
        isFocused = sample != nil || isFocused
    }
}
