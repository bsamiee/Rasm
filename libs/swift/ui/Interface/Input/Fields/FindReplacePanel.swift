internal import Appearance
public import Foundation
internal import Interaction
internal import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct FindOptions: OptionSet, Codable, Hashable, Sendable {
    public static let caseSensitive = Self(rawValue: 1 << 0)
    public static let wholeWord = Self(rawValue: 1 << 1)
    public static let regularExpression = Self(rawValue: 1 << 2)
    public static let wrapAround = Self(rawValue: 1 << 3)

    public static let standard: Self = [.wrapAround]

    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }
}

public enum FindDirection: Hashable, CaseIterable, Sendable {
    case next
    case previous
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FindQuery: Equatable, Hashable, Sendable {
    public var pattern: String
    public var replacement: String
    public var options: FindOptions

    public init(
        pattern: String = "",
        replacement: String = "",
        options: FindOptions = .standard,
    ) {
        self.pattern = pattern
        self.replacement = replacement
        self.options = options
    }
}

public struct FindMatch: Equatable, Hashable, Sendable {
    public let range: NSRange

    public init(range: NSRange) {
        self.range = range
    }
}

public struct FindReplaceResult: Equatable, Sendable {
    public let matches: [FindMatch]
    public let patternError: String?

    public init(matches: [FindMatch] = [], patternError: String? = nil) {
        self.matches = matches
        self.patternError = patternError
    }

    public static let empty = Self()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum FindReplaceEngine: Sendable {
    public static func search(_ query: FindQuery, in text: String) -> FindReplaceResult {
        guard !query.pattern.isEmpty else { return .empty }
        do {
            let regex = try expression(for: query)
            let fullRange = NSRange(location: 0, length: text.utf16.count)
            let hits = regex.matches(in: text, options: [], range: fullRange)
                .filter { match in match.range.length > 0 }
                .map { match in FindMatch(range: match.range) }
            return FindReplaceResult(matches: hits)
        } catch {
            return FindReplaceResult(matches: [], patternError: error.localizedDescription)
        }
    }

    public static func stepIndex(
        current: Int?,
        count: Int,
        direction: FindDirection,
        wrapAround: Bool,
    ) -> Int? {
        guard count > 0 else { return nil }
        guard let current, (0..<count).contains(current) else {
            return direction == .next ? 0 : count - 1
        }
        let candidate = direction == .next ? current + 1 : current - 1
        return switch (candidate, wrapAround) {
            case (0..<count, _): candidate
            case (_, true): candidate < 0 ? count - 1 : 0
            case (_, false): min(max(candidate, 0), count - 1)
        }
    }

    public static func replacing(
        match: FindMatch,
        in text: String,
        with query: FindQuery,
    ) -> (text: String, insertedRange: NSRange)? {
        let source = text as NSString
        let range = match.range
        guard range.location >= 0, range.location <= source.length,
            range.length > 0, range.length <= source.length - range.location
        else { return nil }
        guard !query.pattern.isEmpty, let regex = try? expression(for: query),
            let hit = regex.firstMatch(in: text, options: [.withTransparentBounds, .withoutAnchoringBounds], range: range),
            hit.range == range
        else { return nil }
        let replacementText = replacement(for: hit, using: regex, query: query, in: text)
        let updated = source.replacingCharacters(in: range, with: replacementText)
        return (updated, NSRange(location: range.location, length: replacementText.utf16.count))
    }

    public static func replacingAll(
        in text: String,
        with query: FindQuery,
    ) -> (text: String, count: Int)? {
        guard !query.pattern.isEmpty, let regex = try? expression(for: query) else { return nil }
        let source = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
            .filter { hit in hit.range.length > 0 }
        guard !matches.isEmpty else { return nil }
        let replaced = matches.reduce(into: (text: "", end: 0)) { state, hit in
            state.text += source.substring(with: NSRange(location: state.end, length: hit.range.location - state.end))
            state.text += replacement(for: hit, using: regex, query: query, in: text)
            state.end = NSMaxRange(hit.range)
        }
        return (replaced.text + source.substring(from: replaced.end), matches.count)
    }

    private static func expression(for query: FindQuery) throws -> NSRegularExpression {
        let pattern = query.options.contains(.regularExpression) ? query.pattern : NSRegularExpression.escapedPattern(for: query.pattern)
        let bounded = query.options.contains(.wholeWord) ? "\\b(?:\(pattern))\\b" : pattern
        return try NSRegularExpression(pattern: bounded, options: query.options.contains(.caseSensitive) ? [] : [.caseInsensitive])
    }

    private static func replacement(for match: NSTextCheckingResult, using regex: NSRegularExpression, query: FindQuery, in text: String) -> String {
        query.options.contains(.regularExpression)
            ? regex.replacementString(for: match, in: text, offset: 0, template: query.replacement)
            : query.replacement
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FindReplacePanel: View {
    @Binding private var query: FindQuery
    private let matchCount: Int
    private let activeMatchIndex: Int?
    private let patternError: String?
    private let showsReplace: Bool
    private let onStep: @MainActor (FindDirection) -> Void
    private let onReplace: (@MainActor () -> Void)?
    private let onReplaceAll: (@MainActor () -> Void)?
    private let onDismiss: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var isReplaceExpanded: Bool
    @FocusState private var focusedOption: FindOptions?

    public init(
        query: Binding<FindQuery>,
        matchCount: Int,
        activeMatchIndex: Int? = nil,
        patternError: String? = nil,
        showsReplace: Bool = true,
        onStep: @escaping @MainActor (FindDirection) -> Void,
        onReplace: (@MainActor () -> Void)? = nil,
        onReplaceAll: (@MainActor () -> Void)? = nil,
        onDismiss: @escaping @MainActor () -> Void,
    ) {
        _query = query
        self.matchCount = max(0, matchCount)
        self.activeMatchIndex = activeMatchIndex
        self.patternError = patternError
        self.showsReplace = showsReplace
        self.onStep = onStep
        self.onReplace = onReplace
        self.onReplaceAll = onReplaceAll
        self.onDismiss = onDismiss
        _isReplaceExpanded = State(initialValue: showsReplace && onReplace != nil)
    }

    private var validation: FieldValidation {
        patternError.map { message in .invalid(Text(verbatim: message)) } ?? .valid
    }

    private var summaryText: Text {
        switch (query.pattern.isEmpty, patternError != nil, matchCount, activeMatchIndex) {
            case (true, _, _, _):
                Text(verbatim: "")
            case (false, true, _, _):
                Text(.error)
            case (false, false, 0, _):
                Text("No matches", bundle: .module)
            case (false, false, let total, let index?) where (0..<total).contains(index):
                Text("\(Text(index + 1, format: .number)) of \(Text(total, format: .number))", bundle: .module)
            case (false, false, let total, _):
                Text(total, format: .number)
        }
    }

    public var body: some View {
        let shape = theme.radii.concentricShape(tier: .panel)
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                if showsReplace, onReplace != nil {
                    Button {
                        isReplaceExpanded.toggle()
                    } label: {
                        Image(systemName: isReplaceExpanded ? "chevron.down" : "chevron.forward")
                            .font(theme.typography.caption)
                            .foregroundStyle(theme.colors.secondary)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(isReplaceExpanded ? "Hide replace" : "Show replace", bundle: .module))
                }

                FieldControl(
                    LocalizedStringResource("Find", bundle: .module),
                    text: $query.pattern,
                    mode: .search(prompt: Text(.find), showsClearButton: true) {
                        onStep(.next)
                    },
                    validation: validation,
                    chrome: .inset,
                )

                summaryText
                    .font(theme.typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(patternError != nil ? theme.colors.destructive : theme.colors.secondary)
                    .frame(minWidth: 52, alignment: .trailing)

                optionToggle(flag: .caseSensitive, symbol: "textformat", label: LocalizedStringResource("Match case", bundle: .module))
                optionToggle(flag: .wholeWord, symbol: "character.textbox", label: LocalizedStringResource("Whole word", bundle: .module))
                optionToggle(flag: .regularExpression, symbol: "asterisk", label: LocalizedStringResource("Regular expression", bundle: .module))

                Button {
                    onStep(.previous)
                } label: {
                    Image(systemName: "chevron.up")
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(matchCount == 0)
                .accessibilityLabel(Text("Previous match", bundle: .module))

                Button {
                    onStep(.next)
                } label: {
                    Image(systemName: "chevron.down")
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(matchCount == 0)
                .accessibilityLabel(Text("Next match", bundle: .module))

                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(.dismiss))
            }

            if showsReplace, isReplaceExpanded, let onReplace {
                HStack(spacing: theme.spacing.xs) {
                    FieldControl(
                        LocalizedStringResource("Replace", bundle: .module),
                        text: $query.replacement,
                        mode: .plain(prompt: Text("Replace", bundle: .module)),
                        chrome: .inset,
                    )

                    Button(LocalizedStringResource("Replace", bundle: .module)) {
                        onReplace()
                    }
                    .disabled(matchCount == 0 || activeMatchIndex == nil)

                    if let onReplaceAll {
                        Button(LocalizedStringResource("Replace All", bundle: .module)) {
                            onReplaceAll()
                        }
                        .disabled(matchCount == 0)
                    }
                }
                .padding(.leading, 24)
            }
        }
        .padding(theme.spacing.sm)
        .surface(.panel, in: shape)
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
        .motionAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy), value: isReplaceExpanded)
        .trackFocusModality()
    }

    private func optionToggle(flag: FindOptions, symbol: String, label: LocalizedStringResource) -> some View {
        let isActive = query.options.contains(flag)
        return Button {
            query.options.formSymmetricDifference(flag)
        } label: {
            Image(systemName: symbol)
                .font(theme.typography.caption)
                .foregroundStyle(isActive ? theme.colors.accent : theme.colors.secondary)
                .frame(width: 22, height: 22)
                .background {
                    if isActive {
                        theme.radii.concentricShape(tier: .control)
                            .fill(theme.colors[.selected])
                    }
                }
        }
        .buttonStyle(.plain)
        .focused($focusedOption, equals: flag)
        .focusEffectDisabled()
        .focusVisibleRing(isFocused: focusedOption == flag)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}
