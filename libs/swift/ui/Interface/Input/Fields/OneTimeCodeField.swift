internal import AppKit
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

    private var spacing: CGFloat { theme.field.codeCellSpacing ?? theme.spacing.xxs }

    public var body: some View {
        let input = Binding(get: { entry }, set: receive)
        let field = TextField(text: input, selection: $selection) { Text(title) }.textContentType(.oneTimeCode).autocorrectionDisabled().writingToolsBehavior(.disabled).focused($isFocused)
        Group {
            switch presentation {
            case .inline: field.monospacedDigit()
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
        default: entry.count..<entry.count
        }
    }

    private var cells: some View {
        let characters = Array(entry)
        let start = min(offsets.lowerBound, format.length - 1)
        let highlighted = isEnabled && isFocused ? start..<max(start + 1, offsets.upperBound) : 0..<0
        let shape = theme.surfaceShape(.control)
        return HStack(spacing: spacing) {
            ForEach(0..<format.length, id: \.self) { index in
                let ink: SolvedColorScheme.Role = !isEnabled ? .disabled : index < characters.count ? .primary : .muted
                let selected = highlighted.contains(index)
                Text(verbatim: (index < characters.count ? characters[index] : format.placeholder).map(String.init) ?? " ").foregroundStyle(.theme(ink)).frame(
                    maxWidth: .infinity, maxHeight: .infinity
                ).background(.theme(selected ? .selected : .surface), in: shape).hairlineBorder(
                    .theme(refusal ?? (selected ? .accent : .borderSubtle)), in: shape, widthMultiplier: selected ? theme.controls.validationBorderMultiplier : 1)
            }
        }.font(theme.typography.code).monospacedDigit().environment(\.layoutDirection, .leftToRight).contentShape(.interaction, .rect).onGeometryChange(for: CGFloat.self, of: \.size.width) {
            measured in width = max(1, measured)
        }.gesture(DragGesture(minimumDistance: 0).onChanged { select(from: $0.startLocation.x, to: $0.location.x) }).simultaneousGesture(
            TapGesture(count: 2).onEnded { selection = TextSelection(range: entry.startIndex..<entry.endIndex) }
        ).pointerStyle(.horizontalText).allowsHitTesting(isEnabled).accessibilityHidden(true)
    }

    private func receive(_ typed: String) {
        let edit = NSTextInputContext.isComposing ? nil : format.entry(typed, replacing: text)
        let edited = typed.dropLast(zip(typed.reversed(), entry.reversed()).prefix { left, right in left == right }.count)
        entry = typed
        edit.map { code, isComplete in
            let caret = format.normalized(String(edited)).count
            $text.commit(code)
            let accepted = format.normalized(text)
            show(accepted, selecting: caret..<caret)
            (isComplete && accepted == code ? onComplete : nil)?(accepted)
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

    private func select(from start: CGFloat, to end: CGFloat) {
        let cell = { (x: CGFloat) in Int(min(max(0, (x + spacing / 2) / (width + spacing) * CGFloat(format.length)), CGFloat(format.length - 1))) }
        let (first, last) = (cell(min(start, end)), cell(max(start, end)))
        selection = placed(first..<(first == last ? first : last + 1), in: entry)
        isFocused = true
    }
}
