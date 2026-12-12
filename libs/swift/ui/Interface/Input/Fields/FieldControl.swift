internal import AppKit
internal import Appearance
public import Foundation
public import Interaction
internal import Motion
public import SwiftUI
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldMode: ~Sendable {
    case plain(Binding<String>, prompt: Text? = nil, axis: Axis = .horizontal)
    case multiline(Binding<String>, prompt: Text? = nil, lineLimit: ClosedRange<Int> = 3...8)
    case secure(Binding<String>, prompt: Text? = nil, reveal: SecretReveal = .untilResigned, copyTTL: Duration? = .seconds(30))
    case search(Binding<String>, prompt: Text? = nil, showsClearButton: Bool = true, onSubmit: @MainActor () -> Void = {})
    case numeric(Binding<Double>, scale: NumericScale, format: FloatingPointFormatStyle<Double> = .number, unit: Text? = nil, scrubbing: Axis? = .horizontal)
    case code(Binding<String>, format: OneTimeCodeFormat = OneTimeCodeFormat(), onComplete: @MainActor (String) -> Void = { _ in })
}

public enum SecretReveal: Hashable, Sendable { case never, untilResigned, untilMasked }

private enum TextDisplay: Hashable { case plain, masked }

// --- [MODELS] --------------------------------------------------------------------------

public struct OneTimeCodeFormat: Hashable, Sendable {
    public let length: Int
    public let allowed: CharacterSet

    public init(length: Int = 6, allowed: CharacterSet = CharacterSet(charactersIn: "0"..."9")) {
        self.length = max(1, length)
        self.allowed = allowed
    }

    public func normalized(_ candidate: String) -> String { String(candidate.lazy.filter { character in character.unicodeScalars.allSatisfy(allowed.contains) }.prefix(length)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LocalizedStringResource { public static var oneTimeCode: Self { Self("One-time code", bundle: .module) } }

extension String {
    public subscript(number format: FloatingPointFormatStyle<Double>) -> Double {
        get { format.number(in: self) ?? 0 }
        set { self = newValue.formatted(format) }
    }
}

extension FloatingPointFormatStyle<Double> { fileprivate func number(in text: String) -> Double? { (try? parseStrategy.parse(text)) ?? Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) } }

extension NSPasteboard.PasteboardType {
    static let concealed = Self("org.nspasteboard.ConcealedType")
    static let transient = Self("org.nspasteboard.TransientType")
}

extension NSPasteboard {
    @MainActor func writeSecret(_ secret: String, expiringAfter ttl: Duration, on clock: some Clock<Duration> = ContinuousClock()) -> Bool {
        let item = NSPasteboardItem()
        item.setString(secret, forType: .string)
        [.concealed, .transient].forEach { item.setData(Data(), forType: $0) }
        clearContents()
        let isWritten = writeObjects([item])
        let written = changeCount
        Task {
            try? await clock.sleep(for: ttl)
            (ttl > .zero && changeCount == written ? self : nil)?.clearContents()
        }
        return isWritten
    }
}

extension View {
    fileprivate func textEntry(_ focus: FocusState<TextDisplay?>.Binding, as display: TextDisplay = .plain) -> some View {
        textFieldStyle(.plain).focusEffectDisabled().focused(focus, equals: display)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FieldControl<Leading: View, Trailing: View>: View {
    private let title: Text
    private let mode: FieldMode
    private let validation: FieldValidation?
    private let chrome: FieldChrome?
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @FocusState private var focus: TextDisplay?

    public init(
        _ title: LocalizedStringResource, mode: FieldMode, validation: FieldValidation? = nil, chrome: FieldChrome? = nil, @ContentBuilder leading: () -> Leading = { EmptyView() },
        @ContentBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = Text(title)
        self.mode = mode
        self.validation = validation
        self.chrome = chrome
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: theme.spacing.xs) {
            leading
            switch mode {
            case .plain(let text, let prompt, let axis): TextField(text: text, prompt: prompt, axis: axis) { title }.textEntry($focus)
            case .multiline(let text, let prompt, let lineLimit): TextField(text: text, prompt: prompt, axis: .vertical) { title }.lineLimit(lineLimit).textEntry($focus)
            case .secure(let text, let prompt, let reveal, let copyTTL): SecureEntry(title: title, text: text, prompt: prompt, reveal: reveal, copyTTL: copyTTL, focus: $focus)
            case .search(let text, let prompt, let showsClearButton, let onSubmit):
                HStack(spacing: theme.spacing.xs) {
                    Image(systemName: "magnifyingglass").font(theme.typography.callout).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
                    TextField(text: text, prompt: prompt ?? Text(.search)) { title }.textEntry($focus).onSubmit(onSubmit).onKeyPress(.escape) {
                        exchange(&text.wrappedValue, with: "").isEmpty ? .ignored : .handled
                    }
                    (showsClearButton && !text.wrappedValue.isEmpty ? text : nil).map { text in
                        FieldClearButton(label: LocalizedStringResource("Clear search", bundle: .module)) { text.wrappedValue = "" }
                    }
                }.motionAnimation(theme.motion.animation(for: .micro), value: text.wrappedValue.isEmpty)
            case .numeric(let value, let scale, let format, let unit, let scrubbing):
                NumericEntry(title: title, value: value, scale: scale, format: format, unit: unit, scrubbing: scrubbing, focus: $focus)
            case .code(let text, let format, let onComplete): CodeEntry(title: title, text: text, format: format, onComplete: onComplete, focus: $focus)
            }
            trailing
        }.modifier(FieldChromeModifier(validation: validation, chrome: chrome, isFocused: focus != nil))
    }
}

private struct SecureEntry: View {
    let title: Text
    @Binding var text: String
    let prompt: Text?
    let reveal: SecretReveal
    let copyTTL: Duration?
    let focus: FocusState<TextDisplay?>.Binding
    @Environment(\.theme) private var theme
    @State private var display = TextDisplay.masked
    @FocusState private var isRevealFocused: Bool

    var body: some View {
        Group {
            switch display {
            case .masked: SecureField(text: $text, prompt: prompt) { title }.textEntry(focus, as: .masked)
            case .plain:
                TextField(text: $text, prompt: prompt) { title }.textEntry(focus).onWindowEvent { event, _ in
                    display = reveal == .untilResigned && [.resignedKey, .applicationDeactivated, .miniaturized, .willClose].contains(event) ? .masked : display
                }.onDisappear { display = reveal == .untilResigned ? .masked : display }
            }
        }.onChange(of: reveal) { display = reveal == .never ? .masked : display }

        (text.isEmpty ? nil : copyTTL).map { ttl in CopyFeedbackButton(Text("Copy secret", bundle: .module)) { NSPasteboard.general.writeSecret(text, expiringAfter: ttl) } }

        switch reveal {
        case .never: EmptyView()
        case .untilResigned, .untilMasked:
            Button {
                let next: TextDisplay = display == .masked ? .plain : .masked
                display = next
                focus.wrappedValue = focus.wrappedValue.map { _ in next }
            } label: {
                Image(systemName: display == .masked ? "eye" : "eye.slash").font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
            }.buttonStyle(.plain).focused($isRevealFocused).focusEffectDisabled().focusVisibleRing(isFocused: isRevealFocused, tier: .pill).accessibilityLabel(
                Text(display == .masked ? "Show value" : "Hide value", bundle: .module))
        }
    }
}

private struct NumericEntry: View {
    let title: Text
    @Binding var value: Double
    let scale: NumericScale
    let format: FloatingPointFormatStyle<Double>
    let unit: Text?
    let scrubbing: Axis?
    let focus: FocusState<TextDisplay?>.Binding
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var draft: String?
    @FocusState private var isScrubFocused: Bool

    var body: some View {
        TextField(text: Binding(get: { draft ?? scale.clamp(value).formatted(format) }, set: { draft = $0 })) { title }.monospacedDigit().textEntry(focus).onSubmit(commit).onChange(
            of: focus.wrappedValue, commit
        ).onKeyPress(keys: isEnabled ? [.upArrow, .downArrow] : [], phases: [.down, .repeat]) { press in
            ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: .vertical, layoutDirection: .leftToRight).map { delta in
                commit()
                value = scale.advance(value, steps: 1, scaleMultiplier: delta.y)
                return .handled
            } ?? .ignored
        }.onKeyPress(.escape) { draft.take() == nil ? .ignored : .handled }

        switch scrubbing {
        case nil: unit?.font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
        case let axis?:
            Group { unit ?? Text(Image(systemName: axis == .horizontal ? "arrow.left.and.right" : "arrow.up.and.down")) }.font(theme.typography.caption).foregroundStyle(
                isEnabled ? theme.colors.secondary : theme.colors.disabled
            ).focusable(isEnabled).focused($isScrubFocused).focusEffectDisabled().focusVisibleRing(isFocused: isScrubFocused).accessibilityElement(children: .ignore).accessibilityLabel(title)
                .accessibilityValue(Text(value, format: format)).valueScrubbing(
                    Binding(
                        get: { value },
                        set: { updated, transaction in
                            $value.transaction(transaction).wrappedValue = updated
                            draft = nil
                        }), scale: scale, axis: axis)
        }
    }

    private func commit() { draft.take().map { text in value = format.number(in: text).map { scale.snap($0) } ?? scale.clamp(value) } }
}

private struct CodeEntry: View {
    let title: Text
    @Binding var text: String
    let format: OneTimeCodeFormat
    let onComplete: @MainActor (String) -> Void
    let focus: FocusState<TextDisplay?>.Binding
    @Environment(\.theme) private var theme
    @State private var completed: String?

    var body: some View {
        TextField(text: $text) { title }.font(theme.typography.code).monospacedDigit().textContentType(.oneTimeCode).writingToolsBehavior(.disabled).autocorrectionDisabled().textEntry(focus).onChange(
            of: text, initial: true
        ) { _, typed in
            let code = format.normalized(typed)
            let complete = code.count == format.length ? code : nil
            let previous = exchange(&completed, with: complete)
            (code == typed ? nil : code).map { text = $0 }
            (complete == previous ? nil : complete).map(onComplete)
        }
    }
}
