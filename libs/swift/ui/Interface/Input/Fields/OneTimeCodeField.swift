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
    @State private var entry = ""
    @State private var selection: TextSelection?
    @State private var width: CGFloat = 1
    @FocusState private var isFocused: Bool

    public init(
        _ title: LocalizedStringResource, text: Binding<String>, format: OneTimeCodeFormat = OneTimeCodeFormat(), presentation: Presentation = .segmented,
        onComplete: @escaping @MainActor (String) -> Void = { _ in }
    ) { (self.title, _text, self.format, self.presentation, self.onComplete) = (title, text, format, presentation, onComplete) }

    public var body: some View {
        let field = TextField(text: $entry, selection: $selection) { Text(title) }.textContentType(.oneTimeCode).autocorrectionDisabled().writingToolsBehavior(.disabled).focused($isFocused)
        Group {
            switch presentation {
            case .inline: field.monospacedDigit()
            case .segmented:
                field.textFieldStyle(.plain).focusEffectDisabled().font(theme.typography.code).padding(.vertical, theme.field.codeCellInset).opacity(0.011).overlay { cells }.modifier(FieldCaption())
            }
        }.onChange(of: text, initial: true) { entry = format.normalized(text) }.onChange(of: entry) { _, typed in
            let (code, isComplete) = format.entry(typed, replacing: text)
            entry = code
            $text.commit(code)
            (isComplete ? onComplete : nil)?(code)
        }
    }

    private func offset(of index: String.Index) -> Int { entry.distance(from: entry.startIndex, to: min(index, entry.endIndex)) }

    private var active: Range<Int> {
        let last = min(entry.count, format.length - 1)
        return switch selection?.indices {
        case .selection(let range)? where !range.isEmpty: offset(of: range.lowerBound)..<offset(of: range.upperBound)
        case .selection(let caret)?: Range(min(offset(of: caret.lowerBound), last)...min(offset(of: caret.lowerBound), last))
        case .multiSelection, nil: Range(last...last)
        @unknown default: Range(last...last)
        }
    }

    private func select(from start: CGFloat, to end: CGFloat) {
        let cell = { (x: CGFloat) in min(max(0, Int(x / width * CGFloat(format.length))), format.length - 1) }
        let (first, last) = (min(cell(start), cell(end)), max(cell(start), cell(end)))
        let position = { (offset: Int) in entry.index(entry.startIndex, offsetBy: min(offset, entry.count)) }
        selection = first == last ? TextSelection(insertionPoint: position(first)) : TextSelection(range: position(first)..<position(last + 1))
        isFocused = true
    }

    private var cells: some View {
        let characters = Array(entry)
        let highlighted = isEnabled && isFocused ? active : 0..<0
        return HStack(spacing: theme.field.codeCellSpacing ?? theme.spacing.xxs) {
            ForEach(0..<format.length, id: \.self) { index in
                let ink: SolvedColorScheme.Role = !isEnabled ? .disabled : index < characters.count ? .primary : .muted
                Text(verbatim: (index < characters.count ? characters[index] : format.placeholder).map(String.init) ?? " ").foregroundStyle(.theme(ink)).frame(
                    maxWidth: .infinity, maxHeight: .infinity
                ).modifier(OneTimeCodeCell(isActive: highlighted.contains(index)))
            }
        }.font(theme.typography.code).monospacedDigit().environment(\.layoutDirection, .leftToRight).contentShape(.interaction, .rect).onGeometryChange(for: CGFloat.self, of: \.size.width) {
            measured in width = max(1, measured)
        }.gesture(DragGesture(minimumDistance: 0).onChanged { select(from: $0.startLocation.x, to: $0.location.x) }).simultaneousGesture(
            TapGesture(count: 2).onEnded { selection = TextSelection(range: entry.startIndex..<entry.endIndex) }
        ).pointerStyle(.horizontalText).accessibilityHidden(true)
    }
}

private struct OneTimeCodeCell: ViewModifier {
    let isActive: Bool

    @Environment(\.theme) private var theme
    @Environment(\.fieldValidation.traits.role) private var refusal

    func body(content: Content) -> some View {
        let shape = theme.surfaceShape(.control)
        let (fill, border, width): (AnyShapeStyle, SolvedColorScheme.Role, CGFloat) =
            isActive ? (AnyShapeStyle(SolvedColorScheme.Role.selected), .accent, theme.controls.validationBorderMultiplier) : (AnyShapeStyle(SolvedColorScheme.Role.surface), .borderSubtle, 1)
        content.background(fill, in: shape).hairlineBorder(.theme(refusal ?? border), in: shape, widthMultiplier: width)
    }
}
