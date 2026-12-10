public import AppKit
internal import Appearance
public import CasePaths
public import Foundation
public import Interaction
internal import Motion
public import SwiftUI
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable
public enum FieldMode: ~Sendable {
    case plain(prompt: Text? = nil, axis: Axis = .horizontal)
    case secure(prompt: Text? = nil, allowsReveal: Bool = true, autoRemaskOnResign: Bool = true, copyTTL: Duration? = SecretClipboard<ContinuousClock>.defaultTTL)
    case search(prompt: Text? = nil, showsClearButton: Bool = true, onSubmit: (@MainActor () -> Void)? = nil)
    case numeric(scale: NumericScale, format: FloatingPointFormatStyle<Double> = .number, unit: Text? = nil, allowsScrubbing: Bool = true)
    case code(format: OneTimeCodeFormat = OneTimeCodeFormat(), onComplete: (@MainActor (String) -> Void)? = nil)
    case multiline(prompt: Text? = nil, lineLimit: ClosedRange<Int> = 3...8)
}

private enum FocusTarget: Hashable {
    case primary, concealed, revealed
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OneTimeCodeFormat: Equatable, Hashable, Sendable {
    public let length: Int
    public let allowed: CharacterSet

    public init(length: Int = 6, allowed: CharacterSet = CharacterSet(charactersIn: "0123456789")) {
        self.length = max(1, length)
        self.allowed = allowed
    }

    public func normalized(_ candidate: String) -> String {
        let accepted = candidate.lazy.filter { character in
            character.unicodeScalars.allSatisfy(allowed.contains)
        }
        return String(accepted.prefix(length))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class SecretClipboard<ClockType: Clock<Duration>> {
    // --- [CONSTANTS]

    public nonisolated static var concealedType: NSPasteboard.PasteboardType {
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    }

    public nonisolated static var transientType: NSPasteboard.PasteboardType {
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    }

    public nonisolated static var defaultTTL: Duration { .seconds(30) }

    // --- [STATE]

    private let clock: ClockType
    private let pasteboard: NSPasteboard
    private var clearTask: Task<Void, Never>?
    private var recordedChangeCount: Int?

    public init(clock: ClockType, pasteboard: NSPasteboard = .general) {
        self.clock = clock
        self.pasteboard = pasteboard
    }

    isolated deinit {
        clearTask?.cancel()
    }

    // --- [OPERATIONS]

    @discardableResult
    public func copy(_ secret: String, ttl: Duration? = SecretClipboard.defaultTTL) -> Int {
        clearTask?.cancel()
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(secret, forType: .string)
        item.setData(Data(), forType: Self.concealedType)
        item.setData(Data(), forType: Self.transientType)
        pasteboard.writeObjects([item])
        let snapshotCount = pasteboard.changeCount
        recordedChangeCount = snapshotCount

        if let ttl, ttl > .zero {
            let clock = self.clock
            clearTask = Task { @MainActor [weak self] in
                do {
                    try await clock.sleep(for: ttl)
                } catch {
                    return
                }
                guard let self, recordedChangeCount == snapshotCount, pasteboard.changeCount == snapshotCount else { return }
                pasteboard.clearContents()
                recordedChangeCount = nil
            }
        }
        return snapshotCount
    }

    public func clearIfUnchanged() {
        clearTask?.cancel()
        clearTask = nil
        if let recordedChangeCount, pasteboard.changeCount == recordedChangeCount {
            pasteboard.clearContents()
        }
        recordedChangeCount = nil
    }
}

extension SecretClipboard where ClockType == ContinuousClock {
    public static let shared = SecretClipboard()

    public convenience init(pasteboard: NSPasteboard = .general) {
        self.init(clock: ContinuousClock(), pasteboard: pasteboard)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FieldControl<Leading: View, Trailing: View>: View {
    // --- [TYPES]

    private enum Storage {
        case plain(Binding<String>, prompt: Text?, axis: Axis, lineLimit: ClosedRange<Int>? = nil)
        case secure(Binding<String>, prompt: Text?, allowsReveal: Bool, autoRemaskOnResign: Bool, copyTTL: Duration?)
        case search(Binding<String>, prompt: Text?, showsClearButton: Bool, onSubmit: (@MainActor () -> Void)?)
        case numeric(Binding<Double>, scale: NumericScale, format: FloatingPointFormatStyle<Double>, unit: Text?, allowsScrubbing: Bool)
        case code(Binding<String>, format: OneTimeCodeFormat, onComplete: (@MainActor (String) -> Void)?)

        @MainActor
        init(text: Binding<String>, mode: FieldMode) {
            self =
                switch mode {
                    case .plain(let prompt, let axis): .plain(text, prompt: prompt, axis: axis)
                    case .multiline(let prompt, let lineLimit): .plain(text, prompt: prompt, axis: .vertical, lineLimit: lineLimit)
                    case .secure(let prompt, let allowsReveal, let autoRemaskOnResign, let copyTTL):
                        .secure(text, prompt: prompt, allowsReveal: allowsReveal, autoRemaskOnResign: autoRemaskOnResign, copyTTL: copyTTL)
                    case .search(let prompt, let showsClearButton, let onSubmit):
                        .search(text, prompt: prompt, showsClearButton: showsClearButton, onSubmit: onSubmit)
                    case .numeric(let scale, let format, let unit, let allowsScrubbing):
                        .numeric(
                            Binding(
                                get: { (try? format.parseStrategy.parse(text.wrappedValue)) ?? Double(text.wrappedValue) ?? 0 },
                                set: { updated, transaction in text.transaction(transaction).wrappedValue = updated.formatted(format) },
                            ),
                            scale: scale,
                            format: format,
                            unit: unit,
                            allowsScrubbing: allowsScrubbing,
                        )
                    case .code(let format, let onComplete): .code(text, format: format, onComplete: onComplete)
                }
        }
    }

    // --- [STATE]

    private let title: Text
    private let storage: Storage
    private let validation: FieldValidation?
    private let chrome: FieldChrome?
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @FocusState private var activeFocus: FocusTarget?

    // --- [INITIALIZERS]

    public init(
        _ title: LocalizedStringResource,
        text: Binding<String>,
        mode: FieldMode = .plain(),
        validation: FieldValidation? = nil,
        chrome: FieldChrome? = nil,
        @ContentBuilder leading: () -> Leading = { EmptyView() },
        @ContentBuilder trailing: () -> Trailing = { EmptyView() },
    ) {
        self.title = Text(title)
        storage = Storage(text: text, mode: mode)
        self.validation = validation
        self.chrome = chrome
        self.leading = leading()
        self.trailing = trailing()
    }

    public init(
        _ title: LocalizedStringResource,
        value: Binding<Double>,
        scale: NumericScale,
        format: FloatingPointFormatStyle<Double> = .number,
        unit: Text? = nil,
        allowsScrubbing: Bool = true,
        validation: FieldValidation? = nil,
        chrome: FieldChrome? = nil,
        @ContentBuilder leading: () -> Leading = { EmptyView() },
        @ContentBuilder trailing: () -> Trailing = { EmptyView() },
    ) {
        self.title = Text(title)
        storage = .numeric(value, scale: scale, format: format, unit: unit, allowsScrubbing: allowsScrubbing)
        self.validation = validation
        self.chrome = chrome
        self.leading = leading()
        self.trailing = trailing()
    }

    public static func oneTimeCode(
        text: Binding<String>,
        title: LocalizedStringResource? = nil,
        format: OneTimeCodeFormat = OneTimeCodeFormat(),
        validation: FieldValidation? = nil,
        chrome: FieldChrome? = nil,
        onComplete: (@MainActor (String) -> Void)? = nil,
    ) -> Self where Leading == EmptyView, Trailing == EmptyView {
        Self(
            title ?? LocalizedStringResource("One-time code", bundle: .module),
            text: text,
            mode: .code(format: format, onComplete: onComplete),
            validation: validation,
            chrome: chrome,
        )
    }

    // --- [BODY]

    public var body: some View {
        HStack(spacing: theme.spacing.xs) {
            leading
            modeBody
            trailing
        }
        .modifier(FieldChromeModifier(validation: validation, chrome: chrome, isFocused: activeFocus != nil))
    }

    @ContentBuilder
    private var modeBody: some View {
        switch storage {
            case .plain(let text, let prompt, let axis, let lineLimit):
                let field = TextField(text: text, prompt: prompt, axis: axis) { title }
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .focused($activeFocus, equals: .primary)
                if let lineLimit {
                    field.lineLimit(lineLimit)
                } else {
                    field
                }

            case .secure(let text, let prompt, let allowsReveal, let autoRemaskOnResign, let copyTTL):
                SecureFieldBody(
                    title: title,
                    text: text,
                    prompt: prompt,
                    allowsReveal: allowsReveal,
                    autoRemaskOnResign: autoRemaskOnResign,
                    copyTTL: copyTTL,
                    activeFocus: $activeFocus,
                )

            case .search(let text, let prompt, let showsClearButton, let onSubmit):
                Image(systemName: "magnifyingglass")
                    .font(theme.typography.callout)
                    .foregroundStyle(theme.colors.secondary)
                    .accessibilityHidden(true)

                TextField(text: text, prompt: prompt ?? Text(.search)) { title }
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .focused($activeFocus, equals: .primary)
                    .onSubmit { onSubmit?() }
                    .onKeyPress(.escape) {
                        guard !text.wrappedValue.isEmpty else { return .ignored }
                        text.wrappedValue = ""
                        return .handled
                    }

                if showsClearButton, !text.wrappedValue.isEmpty {
                    FieldClearButton(label: LocalizedStringResource("Clear search", bundle: .module)) { text.wrappedValue = "" }
                        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: text.wrappedValue.isEmpty)
                }

            case .numeric(let value, let scale, let format, let unit, let allowsScrubbing):
                NumericFieldBody(
                    title: title,
                    value: value,
                    scale: scale,
                    format: format,
                    unit: unit,
                    allowsScrubbing: allowsScrubbing,
                    activeFocus: $activeFocus,
                )

            case .code(let text, let format, let onComplete):
                CodeFieldBody(title: title, text: text, format: format, onComplete: onComplete, activeFocus: $activeFocus)
        }
    }
}

private struct SecureFieldBody: View {
    let title: Text
    @Binding var text: String
    let prompt: Text?
    let allowsReveal: Bool
    let autoRemaskOnResign: Bool
    let copyTTL: Duration?
    let activeFocus: FocusState<FocusTarget?>.Binding
    @Environment(\.theme) private var theme
    @State private var isRevealed = false
    @FocusState private var isRevealFocused: Bool

    var body: some View {
        Group {
            if allowsReveal, isRevealed {
                TextField(text: $text, prompt: prompt) { title }
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .focused(activeFocus, equals: .revealed)
            } else {
                SecureField(text: $text, prompt: prompt) { title }
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .focused(activeFocus, equals: .concealed)
            }
        }
        .onWindowEvent { event, _ in
            guard autoRemaskOnResign, isRevealed else { return }
            switch event {
                case .resignedKey, .applicationDeactivated, .miniaturized, .willClose:
                    if activeFocus.wrappedValue == .revealed {
                        activeFocus.wrappedValue = nil
                    }
                    isRevealed = false
                default:
                    break
            }
        }
        .onDisappear {
            if autoRemaskOnResign { isRevealed = false }
        }
        .onChange(of: allowsReveal) { _, allowed in
            if !allowed { isRevealed = false }
        }

        if let copyTTL, !text.isEmpty {
            CopyFeedbackButton(Text("Copy secret", bundle: .module)) {
                SecretClipboard.shared.copy(text, ttl: copyTTL)
                return true
            }
        }

        if allowsReveal {
            Button {
                let wasFocused = activeFocus.wrappedValue != nil
                isRevealed.toggle()
                if wasFocused {
                    activeFocus.wrappedValue = isRevealed ? .revealed : .concealed
                }
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .font(theme.typography.caption)
                    .foregroundStyle(theme.colors.secondary)
            }
            .buttonStyle(.plain)
            .focused($isRevealFocused)
            .focusEffectDisabled()
            .focusVisibleRing(isFocused: isRevealFocused, tier: .pill)
            .accessibilityLabel(Text(isRevealed ? "Hide value" : "Show value", bundle: .module))
        }
    }
}

private struct NumericFieldBody: View {
    let title: Text
    @Binding var value: Double
    let scale: NumericScale
    let format: FloatingPointFormatStyle<Double>
    let unit: Text?
    let allowsScrubbing: Bool
    let activeFocus: FocusState<FocusTarget?>.Binding
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var draft: String?
    @FocusState private var isScrubFocused: Bool

    var body: some View {
        TextField(
            text: Binding(
                get: { draft ?? scale.clamp(value).formatted(format) },
                set: { draft = $0 },
            )
        ) { title }
        .textFieldStyle(.plain)
        .monospacedDigit()
        .focusEffectDisabled()
        .focused(activeFocus, equals: .primary)
        .onSubmit {
            commitNumericDraft()
        }
        .onChange(of: activeFocus.wrappedValue == .primary) { _, focused in
            if !focused {
                commitNumericDraft()
            }
        }
        .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
            guard isEnabled, press.modifiers.isDisjoint(with: [.control, .command]) else { return .ignored }
            let multiplier = ScrubPrecision(modifiers: press.modifiers).multiplier
            let direction: Double = press.key == .upArrow ? 1 : -1
            commitNumericDraft()
            value = scale.advance(value, steps: direction, scaleMultiplier: multiplier)
            return .handled
        }
        .onKeyPress(.escape) {
            guard draft != nil else { return .ignored }
            draft = nil
            return .handled
        }

        if allowsScrubbing {
            Group {
                if let unit {
                    unit
                } else {
                    Image(systemName: "arrow.left.and.right")
                        .accessibilityHidden(true)
                }
            }
            .font(theme.typography.caption)
            .foregroundStyle(isEnabled ? theme.colors.secondary : theme.colors.disabled)
            .focusable(isEnabled)
            .focused($isScrubFocused)
            .focusEffectDisabled()
            .focusVisibleRing(isFocused: isScrubFocused)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(Text(value, format: format))
            .valueScrubbing(
                Binding(
                    get: { value },
                    set: { updated, transaction in
                        $value.transaction(transaction).wrappedValue = updated
                        draft = nil
                    },
                ),
                scale: scale,
                axis: .horizontal,
            )
        } else if let unit {
            unit
                .font(theme.typography.caption)
                .foregroundStyle(theme.colors.secondary)
        }
    }

    private func commitNumericDraft() {
        guard let draft else { return }
        let parsed: Double? =
            switch Result(catching: { try format.parseStrategy.parse(draft) }) {
                case .success(let value): value
                case .failure: Double(draft.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        value = parsed.map { scale.snap($0) } ?? scale.clamp(value)
        self.draft = nil
    }
}

private struct CodeFieldBody: View {
    let title: Text
    @Binding var text: String
    let format: OneTimeCodeFormat
    let onComplete: (@MainActor (String) -> Void)?
    let activeFocus: FocusState<FocusTarget?>.Binding
    @Environment(\.theme) private var theme
    @State private var lastCompletedCode: String?

    var body: some View {
        TextField(text: $text) { title }
            .textFieldStyle(.plain)
            .font(theme.typography.code)
            .monospacedDigit()
            .textContentType(.oneTimeCode)
            .writingToolsBehavior(.disabled)
            .autocorrectionDisabled()
            .focusEffectDisabled()
            .focused(activeFocus, equals: .primary)
            .onChange(of: text, initial: true) { _, updated in
                let normalized = format.normalized(updated)
                if normalized != updated {
                    text = normalized
                }
                switch (normalized.count == format.length, lastCompletedCode == normalized) {
                    case (true, false):
                        lastCompletedCode = normalized
                        onComplete?(normalized)
                    case (true, true):
                        break
                    case (false, _):
                        lastCompletedCode = nil
                }
            }
    }
}
