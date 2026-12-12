internal import Algorithms
internal import CasePathsCore
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FindOption: String, Codable, Hashable, Sendable {
    case caseSensitive
    case wholeWord
    case regularExpression
    case wrapAround
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FindQuery: Hashable, Sendable {
    public enum Replacement: Hashable, Sendable {
        case active
        case all
    }

    private struct Search: Hashable, Sendable {
        let text: String
        let pattern: String
        let options: Set<FindOption>
        let matches: [NSRange]
        let error: String?
    }

    public var pattern: String
    public var replacement: String
    public var options: Set<FindOption>

    private var lastSearch: Search?
    private var selectedIndex: Int?

    public init(pattern: String = "", replacement: String = "", options: Set<FindOption> = [.wrapAround]) {
        self.pattern = pattern
        self.replacement = replacement
        self.options = options
    }

    private var currentSearch: Search? { lastSearch.flatMap { search in search.pattern.utf16.elementsEqual(pattern.utf16) && search.options == options ? search : nil } }

    public var matches: [NSRange] { currentSearch?.matches ?? [] }

    public var patternError: String? { currentSearch?.error }

    public var activeIndex: Int? { currentSearch.flatMap { _ in selectedIndex } }

    var activeRange: NSRange? { activeIndex.map { matches[$0] } }

    func matches(in text: String) -> [NSRange] { currentSearch.map { search in search.text.utf16.elementsEqual(text.utf16) ? search.matches : [] } ?? [] }

    private var expression: Result<NSRegularExpression, any Error> {
        let body = options.contains(.regularExpression) ? pattern : NSRegularExpression.escapedPattern(for: pattern)
        let bounded = options.contains(.wholeWord) ? #"\b(?:\#(body))\b"# : body
        return Result { try NSRegularExpression(pattern: bounded, options: options.contains(.caseSensitive) ? [] : [.caseInsensitive]) }
    }

    public mutating func search(_ text: String) {
        let stillCurrent = currentSearch.map { search in search.text.utf16.elementsEqual(text.utf16) } ?? false
        switch (pattern.isEmpty, stillCurrent) {
        case (true, _):
            lastSearch = nil
            selectedIndex = nil
        case (false, true): break
        case (false, false):
            let anchor = activeRange?.location
            let outcome = expression.map { regex in regex.matches(in: text, range: NSRange(0..<text.utf16.count)).map(\.range) }
            let ranges = outcome[case: \.success] ?? []
            lastSearch = Search(text: text, pattern: pattern, options: options, matches: ranges, error: outcome[case: \.failure]?.localizedDescription)
            selectedIndex = anchor.flatMap { nearestMatch(atOrAfter: $0) }
        }
    }

    public mutating func step(by offset: Int) {
        let indices = Array(matches.indices)
        selectedIndex = RovingFocus.step(in: indices, current: activeIndex, offset: offset, boundary: options.contains(.wrapAround) ? .wrap : .clamp)
    }

    @discardableResult public mutating func replace(in text: inout String, scope: Replacement = .active) -> (count: Int, lastInsertion: NSRange?) {
        search(text)
        let targets = scope == .all ? matches : activeRange.map { [$0] } ?? []
        let source = text as NSString
        let hits: [(range: NSRange, text: String)] =
            targets.first.flatMap { first in
                expression[case: \.success].map { regex in
                    let range = scope == .all ? NSRange(0..<source.length) : first
                    let expected = Set(targets)
                    return regex.matches(in: text, options: [.withTransparentBounds, .withoutAnchoringBounds], range: range).filter { hit in expected.contains(hit.range) }.map { hit in
                        let inserted = options.contains(.regularExpression) ? regex.replacementString(for: hit, in: text, offset: 0, template: replacement) : replacement
                        return (range: hit.range, text: inserted)
                    }
                }
            } ?? []
        let starts = [0] + hits.dropLast().map(\.range.upperBound)
        let pieces = zip(starts, hits).map { start, hit in source.substring(with: NSRange(start..<hit.range.location)) + hit.text }
        let lastInsertion = hits.last.map { hit in
            let end = pieces.reduce(0) { count, piece in count + piece.utf16.count }
            return NSRange(location: end - hit.text.utf16.count, length: hit.text.utf16.count)
        }
        switch hits.last {
        case let last?:
            text = pieces.joined() + source.substring(from: last.range.upperBound)
            search(text)
            selectedIndex = lastInsertion.flatMap { insertion in nearestMatch(atOrAfter: insertion.upperBound) }
        case nil: break
        }
        return (hits.count, lastInsertion)
    }

    private func nearestMatch(atOrAfter location: Int) -> Int? {
        let ranges = matches
        let index = ranges.partitioningIndex { range in range.location >= location }
        return ranges.indices.contains(index) ? index : options.contains(.wrapAround) ? ranges.indices.first : ranges.indices.last
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FindReplacePanel: View {
    @Binding private var query: FindQuery
    private enum Document {
        case readOnly(String)
        case editable(Binding<String>)

        var text: String {
            switch self {
            case .readOnly(let text): text
            case .editable(let text): text.wrappedValue
            }
        }
    }

    private let document: Document
    private let onDismiss: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @State private var isReplaceExpanded = true
    @FocusState private var focusedOption: FindOption?

    public var body: some View {
        Group {
            switch document {
            case .editable(let text):
                DisclosureGroup(isExpanded: $isReplaceExpanded) {
                    HStack(spacing: theme.spacing.xs) {
                        FieldControl(LocalizedStringResource("Replace", bundle: .module), mode: .plain($query.replacement, prompt: Text("Replace", bundle: .module)), chrome: .inset)
                        Button(LocalizedStringResource("Replace", bundle: .module)) { query.replace(in: &text.wrappedValue) }.disabled(query.activeIndex == nil)
                        Button(LocalizedStringResource("Replace All", bundle: .module)) { query.replace(in: &text.wrappedValue, scope: .all) }.disabled(query.matches.isEmpty)
                    }
                } label: {
                    findRow
                }.disclosureGroupStyle(.automatic)
            case .readOnly: findRow
            }
        }.padding(theme.spacing.sm).surface(.panel, in: theme.radii.concentricShape(tier: .panel)).onExitCommand { (fieldHasMarkedText ? nil : onDismiss)?() }.onChange(
            of: SearchInputs(pattern: query.pattern as NSString, options: query.options, text: document.text as NSString), initial: true
        ) { query.search(document.text) }.motionAnimation(.snappy, value: isReplaceExpanded)
    }

    private struct SearchInputs: Equatable {
        let pattern: NSString
        let options: Set<FindOption>
        let text: NSString
    }

    private var findRow: some View {
        let validation: FieldValidation = query.patternError.map { .invalid(Text(verbatim: $0)) } ?? .valid
        let summary =
            switch (query.pattern.isEmpty, query.patternError, query.matches.count, query.activeIndex) {
            case (true, _, _, _): Text(verbatim: "")
            case (false, _?, _, _): Text(.error)
            case (false, nil, 0, _): Text("No matches", bundle: .module)
            case (false, nil, let count, let index?): Text("\(Text(index + 1, format: .number)) of \(Text(count, format: .number))", bundle: .module)
            case (false, nil, let count, nil): Text(count, format: .number)
            }
        return HStack(spacing: theme.spacing.xs) {
            FieldControl(
                LocalizedStringResource("Find", bundle: .module), mode: .search($query.pattern, prompt: Text("Find", bundle: .module)) { query.step(by: 1) }, validation: validation, chrome: .inset)
            summary.font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors[validation.traits.role ?? .secondary]).frame(minWidth: 52, alignment: .trailing)
            optionToggle(.caseSensitive, LocalizedStringResource("Match case", bundle: .module), systemImage: "textformat")
            optionToggle(.wholeWord, LocalizedStringResource("Whole word", bundle: .module), systemImage: "character.textbox")
            optionToggle(.regularExpression, LocalizedStringResource("Regular expression", bundle: .module), systemImage: "asterisk")
            optionToggle(.wrapAround, LocalizedStringResource("Wrap around", bundle: .module), systemImage: "repeat")
            Group {
                Button(LocalizedStringResource("Previous match", bundle: .module), systemImage: "chevron.up") { query.step(by: -1) }.keyboardShortcut("g", modifiers: [.command, .shift])
                Button(LocalizedStringResource("Next match", bundle: .module), systemImage: "chevron.down") { query.step(by: 1) }.keyboardShortcut("g")
            }.disabled(query.matches.isEmpty)
            Button(.dismiss, systemImage: "xmark", action: onDismiss).buttonStyle(.plain)
        }.labelStyle(.iconOnly)
    }

    private func optionToggle(_ option: FindOption, _ title: LocalizedStringResource, systemImage: String) -> some View {
        let isOn = query.options.contains(option)
        return Button {
            query.options.formSymmetricDifference([option])
        } label: {
            Label(title, systemImage: systemImage).font(theme.typography.caption).foregroundStyle(theme.colors[isOn ? .accent : .secondary]).frame(width: 22, height: 22).background(
                isOn ? theme.colors[.selected].swiftUIColor : .clear, in: theme.radii.concentricShape(tier: .control))
        }.buttonStyle(.plain).focused($focusedOption, equals: option).focusEffectDisabled().focusVisibleRing(isFocused: focusedOption == option).accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

extension FindReplacePanel {
    public init(query: Binding<FindQuery>, text: Binding<String>, onDismiss: @escaping @MainActor () -> Void) { self.init(query: query, document: .editable(text), onDismiss: onDismiss) }

    public init(query: Binding<FindQuery>, text: String, onDismiss: @escaping @MainActor () -> Void) { self.init(query: query, document: .readOnly(text), onDismiss: onDismiss) }
}
