public import AppKit
internal import Appearance
public import CasePaths
public import Foundation
public import Interaction
internal import Motion
internal import Pointer
public import SwiftUI
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldChrome: Hashable, CaseIterable, Sendable {
    case glass
    case outlined
    case inset
    case plain
}

@CasePathable
public enum FieldMode: ~Sendable {
    case plain(prompt: Text? = nil, axis: Axis = .horizontal)
    case secure(prompt: Text? = nil, allowsReveal: Bool = true, autoRemaskOnResign: Bool = true, copyTTL: Duration? = .seconds(30))
    case search(prompt: Text? = nil, showsClearButton: Bool = true, onSubmit: (@MainActor () -> Void)? = nil)
    case numeric(scale: NumericScale, format: FloatingPointFormatStyle<Double> = .number, unit: Text? = nil, allowsScrubbing: Bool = true)
    case code(format: OneTimeCodeFormat = OneTimeCodeFormat(), onComplete: (@MainActor (String) -> Void)? = nil)
    case multiline(prompt: Text? = nil, lineLimit: ClosedRange<Int> = 3...8)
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

extension EnvironmentValues {
    @Entry public var fieldChrome: FieldChrome = .glass
}

extension View {
    public func fieldChrome(_ chrome: FieldChrome) -> some View {
        environment(\.fieldChrome, chrome)
    }
}

public struct FramedTextFieldStyle: TextFieldStyle, Sendable {
    public let validation: FieldValidation?
    public let chrome: FieldChrome?

    public init(validation: FieldValidation? = nil, chrome: FieldChrome? = nil) {
        self.validation = validation
        self.chrome = chrome
    }

    // swift-format-ignore: NoLeadingUnderscores
    public func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .modifier(FieldChromeModifier(validation: validation, chrome: chrome))
    }
}

extension TextFieldStyle where Self == FramedTextFieldStyle {
    public static var framed: FramedTextFieldStyle { FramedTextFieldStyle() }

    public static func framed(
        validation: FieldValidation? = nil,
        chrome: FieldChrome? = nil,
    ) -> FramedTextFieldStyle {
        FramedTextFieldStyle(validation: validation, chrome: chrome)
    }
}

private struct FieldChromeModifier: ViewModifier {
    let validation: FieldValidation?
    let chrome: FieldChrome?
    let isFocusedOverride: Bool?

    @Environment(\.theme) private var theme
    @Environment(\.fieldValidation) private var environmentValidation
    @Environment(\.fieldChrome) private var environmentChrome
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var environmentFocused

    nonisolated init(
        validation: FieldValidation? = nil,
        chrome: FieldChrome? = nil,
        isFocused: Bool? = nil,
    ) {
        self.validation = validation
        self.chrome = chrome
        isFocusedOverride = isFocused
    }

    private var activeValidation: FieldValidation {
        validation ?? environmentValidation
    }

    private var activeChrome: FieldChrome {
        chrome ?? environmentChrome
    }

    private var activeFocused: Bool {
        isFocusedOverride ?? environmentFocused
    }

    func body(content: Content) -> some View {
        let shape = theme.radii.concentricShape(tier: .control)
        let horizontalPadding = theme.spacing.sm
        let verticalPadding = theme.spacing.xs + 2
        let validationBorder = activeValidation.borderRole
        let errorText: Text? = if case .invalid(let caption) = activeValidation { caption } else { nil }

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            decoratedContent(
                content,
                shape: shape,
                horizontalPadding: horizontalPadding,
                verticalPadding: verticalPadding,
                validationBorder: validationBorder,
            )
            .accessibilityCustomContent(
                AccessibilityCustomContentKey(LocalizedStringResource("Error", bundle: #bundle)),
                errorText,
                importance: .high,
            )

            if let caption = activeValidation.caption {
                caption
                    .font(theme.typography.caption)
                    .foregroundStyle(theme.colors[activeValidation.captionRole])
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func decoratedContent(
        _ content: Content,
        shape: ConcentricRectangle,
        horizontalPadding: CGFloat,
        verticalPadding: CGFloat,
        validationBorder: Palette.Role?,
    ) -> some View {
        let base =
            content
            .font(theme.typography.body)
            .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)

        switch activeChrome {
            case .glass:
                base
                    .surface(.field(isFocused: activeFocused), in: shape)
                    .hairlineBorder(
                        theme.colors[validationBorder ?? .borderSubtle],
                        in: shape,
                        widthMultiplier: validationBorder == nil ? 0 : 1.5,
                    )
            case .outlined:
                base
                    .background(shape.fill(theme.colors.surface))
                    .hairlineBorder(
                        theme.colors[validationBorder ?? (activeFocused ? .accent : .border)],
                        in: shape,
                        widthMultiplier: activeFocused || validationBorder != nil ? 1.5 : 1.0,
                    )
                    .contentShape([.interaction, .focusEffect], shape)
            case .inset:
                base
                    .background(shape.fill(theme.colors.canvas))
                    .hairlineBorder(
                        theme.colors[validationBorder ?? (activeFocused ? .accent : .borderSubtle)],
                        in: shape,
                        widthMultiplier: activeFocused || validationBorder != nil ? 1.5 : 1.0,
                    )
                    .contentShape([.interaction, .focusEffect], shape)
            case .plain:
                base
        }
    }
}

public struct FieldControl<Leading: View, Trailing: View>: View {
    // --- [TYPES]

    private enum FocusTarget: Hashable {
        case primary
        case concealed
        case revealed
    }

    // --- [STATE]

    private let title: Text
    @Binding private var text: String
    private let numericBinding: Binding<Double>?
    private let mode: FieldMode
    private let validation: FieldValidation?
    private let chrome: FieldChrome?
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @Environment(\.fieldValidation) private var environmentValidation
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @FocusState private var activeFocus: FocusTarget?
    @State private var isRevealed = false
    @State private var copiedSecret = false
    @State private var lastCompletedCode: String?
    @State private var numericDraft = ""

    private var isFieldFocused: Bool {
        activeFocus != nil
    }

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
        _text = text
        numericBinding = nil
        self.mode = mode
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
        _text = .constant("")
        numericBinding = value
        mode = .numeric(scale: scale, format: format, unit: unit, allowsScrubbing: allowsScrubbing)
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
            title ?? LocalizedStringResource("One-time code", bundle: #bundle),
            text: text,
            mode: .code(format: format, onComplete: onComplete),
            validation: validation,
            chrome: chrome,
        )
    }

    // --- [BODY]

    public var body: some View {
        let resolvedValidation = validation ?? environmentValidation
        HStack(spacing: theme.spacing.xs) {
            leading
            modeBody
            trailing
        }
        .modifier(FieldChromeModifier(validation: resolvedValidation, chrome: chrome, isFocused: isFieldFocused))
        .interactiveControl(
            validation: resolvedValidation.status,
            cursor: .horizontalText,
            in: theme.radii.concentricShape(tier: .control),
        )
    }

    @ViewBuilder
    private var modeBody: some View {
        switch mode {
            case .plain(let prompt, let axis):
                TextField(text: $text, prompt: prompt, axis: axis) { title }
                    .textFieldStyle(.plain)
                    .focused($activeFocus, equals: .primary)

            case .secure(let prompt, let allowsReveal, let autoRemaskOnResign, let copyTTL):
                secureBody(prompt: prompt, allowsReveal: allowsReveal, autoRemaskOnResign: autoRemaskOnResign, copyTTL: copyTTL)

            case .search(let prompt, let showsClearButton, let onSubmit):
                searchBody(prompt: prompt, showsClearButton: showsClearButton, onSubmit: onSubmit)

            case .numeric(let scale, let format, let unit, let allowsScrubbing):
                numericBody(scale: scale, format: format, unit: unit, allowsScrubbing: allowsScrubbing)

            case .code(let format, let onComplete):
                codeBody(format: format, onComplete: onComplete)

            case .multiline(let prompt, let lineLimit):
                TextField(text: $text, prompt: prompt, axis: .vertical) { title }
                    .textFieldStyle(.plain)
                    .lineLimit(lineLimit)
                    .focused($activeFocus, equals: .primary)
        }
    }

    // --- [MODE_VIEWS]

    @ViewBuilder
    private func secureBody(
        prompt: Text?,
        allowsReveal: Bool,
        autoRemaskOnResign: Bool,
        copyTTL: Duration?,
    ) -> some View {
        ZStack(alignment: .leading) {
            SecureField(text: $text, prompt: prompt) { title }
                .textFieldStyle(.plain)
                .focused($activeFocus, equals: .concealed)
                .opacity(isRevealed ? 0 : 1)
                .allowsHitTesting(!isRevealed)
                .accessibilityHidden(isRevealed)

            TextField(text: $text, prompt: prompt) { title }
                .textFieldStyle(.plain)
                .focused($activeFocus, equals: .revealed)
                .opacity(isRevealed ? 1 : 0)
                .allowsHitTesting(isRevealed)
                .accessibilityHidden(!isRevealed)
        }
        .onWindowEvent { event, _ in
            guard autoRemaskOnResign, isRevealed else { return }
            switch event {
                case .resignedKey, .applicationDeactivated, .miniaturized, .willClose:
                    isRevealed = false
                default:
                    break
            }
        }
        .onDisappear {
            if autoRemaskOnResign { isRevealed = false }
        }

        if let copyTTL, !text.isEmpty {
            Button {
                _ = SecretClipboard.shared.copy(text, ttl: copyTTL)
                copiedSecret = true
            } label: {
                Image(systemName: copiedSecret ? "checkmark" : "doc.on.doc")
                    .font(theme.typography.caption)
                    .foregroundStyle(theme.colors.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(copiedSecret ? "Copied" : "Copy secret", bundle: .module))
            .task(id: copiedSecret) {
                guard copiedSecret else { return }
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    return
                }
                copiedSecret = false
            }
        }

        if allowsReveal {
            Button {
                let wasFocused = isFieldFocused
                isRevealed.toggle()
                if wasFocused {
                    activeFocus = isRevealed ? .revealed : .concealed
                }
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .font(theme.typography.caption)
                    .foregroundStyle(theme.colors.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(isRevealed ? "Hide value" : "Show value", bundle: .module))
        }
    }

    @ViewBuilder
    private func searchBody(
        prompt: Text?,
        showsClearButton: Bool,
        onSubmit: (@MainActor () -> Void)?,
    ) -> some View {
        Image(systemName: "magnifyingglass")
            .font(theme.typography.callout)
            .foregroundStyle(theme.colors.secondary)
            .accessibilityHidden(true)

        TextField(text: $text, prompt: prompt ?? Text(.search)) { title }
            .textFieldStyle(.plain)
            .focused($activeFocus, equals: .primary)
            .onSubmit { onSubmit?() }
            .onKeyPress(.escape) {
                guard !text.isEmpty else { return .ignored }
                text = ""
                return .handled
            }

        if showsClearButton, !text.isEmpty {
            Button {
                text = ""
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(theme.typography.callout)
                    .foregroundStyle(theme.colors.muted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Clear search", bundle: .module))
            .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: text.isEmpty)
        }
    }

    @ViewBuilder
    private func numericBody(
        scale: NumericScale,
        format: FloatingPointFormatStyle<Double>,
        unit: Text?,
        allowsScrubbing: Bool,
    ) -> some View {
        let activeValue =
            numericBinding
            ?? Binding(
                get: { Double(text) ?? 0 },
                set: { updated in text = updated.formatted(format) },
            )

        TextField(text: $numericDraft) { title }
            .textFieldStyle(.plain)
            .monospacedDigit()
            .focused($activeFocus, equals: .primary)
            .onAppear {
                numericDraft = scale.clamp(activeValue.wrappedValue).formatted(format)
            }
            .onChange(of: activeValue.wrappedValue) { _, updated in
                if !isFieldFocused {
                    numericDraft = scale.clamp(updated).formatted(format)
                }
            }
            .onSubmit {
                commitNumericDraft(into: activeValue, scale: scale, format: format)
            }
            .onChange(of: isFieldFocused) { _, focused in
                if !focused {
                    commitNumericDraft(into: activeValue, scale: scale, format: format)
                }
            }
            .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                guard isEnabled else { return .ignored }
                let multiplier = ScrubPrecision(modifiers: press.modifiers).multiplier
                let direction: Double = press.key == .upArrow ? 1 : -1
                let stepped = scale.advance(activeValue.wrappedValue, steps: direction, scaleMultiplier: multiplier)
                activeValue.wrappedValue = stepped
                numericDraft = stepped.formatted(format)
                return .handled
            }

        if let unit {
            unit
                .font(theme.typography.caption)
                .foregroundStyle(theme.colors.secondary)
                .valueScrubbing(
                    activeValue,
                    scale: scale,
                    axis: .horizontal,
                )
                .allowsHitTesting(allowsScrubbing && isEnabled)
        }
    }

    private func commitNumericDraft(
        into binding: Binding<Double>,
        scale: NumericScale,
        format: FloatingPointFormatStyle<Double>,
    ) {
        let parsed: Double? =
            switch Result(catching: { try format.parseStrategy.parse(numericDraft) }) {
                case .success(let value): value
                case .failure: Double(numericDraft.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        let committed = parsed.map { value in scale.snap(value) } ?? scale.clamp(binding.wrappedValue)
        binding.wrappedValue = committed
        numericDraft = committed.formatted(format)
    }

    @ViewBuilder
    private func codeBody(
        format: OneTimeCodeFormat,
        onComplete: (@MainActor (String) -> Void)?,
    ) -> some View {
        TextField(text: $text) { title }
            .textFieldStyle(.plain)
            .font(theme.typography.code)
            .monospacedDigit()
            .textContentType(.oneTimeCode)
            .writingToolsBehavior(.disabled)
            .autocorrectionDisabled()
            .focused($activeFocus, equals: .primary)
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
