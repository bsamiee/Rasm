internal import Algorithms
internal import Appearance
internal import CasePathsCore
public import Foundation
internal import Interaction
internal import Motion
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
    // --- [PATTERN]

    public var pattern: String
    public var replacement: String
    public var options: Set<FindOption>

    public init(pattern: String = "", replacement: String = "", options: Set<FindOption> = [.wrapAround]) {
        self.pattern = pattern
        self.replacement = replacement
        self.options = options
    }

    private var expression: Result<NSRegularExpression, CocoaError> {
        let body = options.contains(.regularExpression) ? pattern : NSRegularExpression.escapedPattern(for: pattern)
        return Result {
            try NSRegularExpression(pattern: options.contains(.wholeWord) ? #"\b(?:\#(body))\b"# : body, options: options.contains(.caseSensitive) ? [] : .caseInsensitive)
        }.mapError { error in error as? CocoaError ?? CocoaError(.formatting) }
    }

    // --- [MATCHES]

    public private(set) var outcome: Result<[NSRange], CocoaError>?
    private var cursor: Int?

    public var matches: [NSRange] { outcome?[case: \.success] ?? [] }

    public var activeIndex: Int? {
        cursor.flatMap { cursor in
            let matches = self.matches
            let next = matches.partitioningIndex { match in match.location >= cursor }
            return matches.indices.contains(next) ? next : options.contains(.wrapAround) ? matches.indices.first : matches.indices.last
        }
    }

    public mutating func search(_ text: String) {
        outcome =
            pattern.isEmpty
            ? nil
            : expression.map { regex in regex.matches(in: text, range: NSRange(0..<text.utf16.count)).compactMap { hit in hit.range.length > 0 ? hit.range : nil } }
    }

    public mutating func step(by offset: Int) {
        let active = activeIndex.map { index in matches[index] }
        cursor = RovingFocus.step(in: matches, current: active, offset: offset, boundary: options.contains(.wrapAround) ? .wrap : .clamp)?.location
    }

    public mutating func replace(_ targets: [NSRange], in text: inout String) {
        let source = text as NSString
        let expected = Set(targets)
        let span = NSIntersectionRange(NSRange(0..<source.length), targets.reduce(targets.first ?? NSRange(), NSUnionRange))
        let edited =
            expression[case: \.success].map { regex in
                regex.matches(in: text, options: [.withTransparentBounds, .withoutAnchoringBounds], range: span).filter { hit in expected.contains(hit.range) }.reduce(into: (text: "", end: 0)) {
                    edited, hit in
                    edited.text += source.substring(with: NSRange(edited.end..<hit.range.location))
                    edited.text += options.contains(.regularExpression) ? regex.replacementString(for: hit, in: text, offset: 0, template: replacement) : replacement
                    edited.end = hit.range.upperBound
                }
            } ?? ("", 0)
        cursor = edited.end > 0 ? edited.text.utf16.count : cursor
        text = edited.text + source.substring(from: edited.end)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FindReplacePanel: View {
    @Binding private var query: FindQuery
    private let text: String
    private let document: Binding<String>?
    private let onDismiss: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @State private var isReplaceExpanded = true
    @FocusState private var focusedOption: FindOption?

    public var body: some View {
        Group {
            switch document {
            case let document?:
                DisclosureGroup(isExpanded: $isReplaceExpanded) {
                    HStack(spacing: theme.spacing.xs) {
                        FieldControl(.replace, mode: .plain($query.replacement, prompt: Text(.replace)), chrome: .inset)
                        Button(.replace) { query.activeIndex.map { index in query.replace([query.matches[index]], in: &document.wrappedValue) } }.disabled(query.activeIndex == nil)
                        Button(.replaceAll) { query.replace(query.matches, in: &document.wrappedValue) }.disabled(query.matches.isEmpty)
                    }
                } label: {
                    findRow
                }.disclosureGroupStyle(.automatic)
            case nil: findRow
            }
        }.padding(theme.spacing.sm).surface(.panel, in: theme.radii.concentricShape(tier: .panel)).onExitCommand { onDismiss() }.onChange(
            of: [query.pattern, query.options, text] as [AnyHashable], initial: true
        ) { query.search(text) }.motionAnimation(theme.motion.animation(for: .snappy), value: isReplaceExpanded).trackFocusModality()
    }

    private var findRow: some View {
        let validation: FieldValidation = query.outcome?[case: \.failure].map { error in .invalid(Text(verbatim: error.localizedDescription)) } ?? .valid
        let summary =
            switch (query.outcome, query.activeIndex) {
            case (nil, _): Text(verbatim: "")
            case (.failure?, _): Text(.error)
            case (.success([])?, _): Text("No matches", bundle: .module)
            case (.success(let matches)?, let index?): Text("\(Text(index + 1, format: .number)) of \(Text(matches.count, format: .number))", bundle: .module)
            case (.success(let matches)?, nil): Text(matches.count, format: .number)
            }
        return HStack(spacing: theme.spacing.xs) {
            FieldControl(.find, mode: .search($query.pattern, prompt: Text(.find)) { query.step(by: 1) }, validation: validation, chrome: .inset)
            summary.font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors[validation.traits.role ?? .secondary]).frame(minWidth: 52, alignment: .trailing)
            optionToggle(.caseSensitive, .matchCase, systemImage: "textformat")
            optionToggle(.wholeWord, .wholeWord, systemImage: "character.textbox")
            optionToggle(.regularExpression, .regularExpression, systemImage: "asterisk")
            Group {
                Button(.previousMatch, systemImage: "chevron.up") { query.step(by: -1) }.keyboardShortcut("g", modifiers: [.command, .shift])
                Button(.nextMatch, systemImage: "chevron.down") { query.step(by: 1) }.keyboardShortcut("g")
            }.disabled(query.matches.isEmpty)
            Button(.dismiss, systemImage: "xmark", action: onDismiss).buttonStyle(.plain)
        }.labelStyle(.iconOnly)
    }

    private func optionToggle(_ option: FindOption, _ title: LocalizedStringResource, systemImage: String) -> some View {
        let isOn = query.options.contains(option)
        return Button {
            query.options[contains: option].toggle()
        } label: {
            Label(title, systemImage: systemImage).font(theme.typography.caption).foregroundStyle(theme.colors[isOn ? .accent : .secondary]).frame(width: 22, height: 22).background(
                isOn ? theme.colors[.selected].swiftUIColor : .clear, in: theme.radii.concentricShape(tier: .control))
        }.buttonStyle(.plain).focused($focusedOption, equals: option).focusEffectDisabled().focusVisibleRing(isFocused: focusedOption == option).accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

extension FindReplacePanel {
    public init(query: Binding<FindQuery>, text: Binding<String>, onDismiss: @escaping @MainActor () -> Void) {
        self.init(query: query, text: text.wrappedValue, document: text, onDismiss: onDismiss)
    }

    public init(query: Binding<FindQuery>, text: String, onDismiss: @escaping @MainActor () -> Void) { self.init(query: query, text: text, document: nil, onDismiss: onDismiss) }
}
