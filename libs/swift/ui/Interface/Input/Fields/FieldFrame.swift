internal import AppKit
internal import Color
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldChrome: Hashable, CaseIterable, Sendable { case glass, outlined, inset, plain }

@MemberwiseInit(.public) public struct FieldMetrics: Equatable, Sendable {
    public var spacing: CGFloat? = nil
    public var insetShadow: Elevation.Shadow = .init(radius: 2, yOffset: 1, opacity: 0.2)
    public var codeCellSpacing: CGFloat? = nil
    public var codeCellInset: CGFloat = 4
    public var recentSearchLimit: Int = 10
}

public struct FramedTextFieldStyle: TextFieldStyle, Sendable { public func _body(configuration: TextField<Self._Label>) -> some View { configuration.textFieldStyle(.plain).fieldFrame() } }

struct EditingRegionKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

private struct FieldFrame: ViewModifier {
    let chrome: FieldChrome?
    let isActive: Bool
    let pointerStyle: PointerStyle?

    @Environment(\.theme) private var theme
    @Environment(\.fieldValidation.traits) private var validation
    @Environment(\.fieldChrome) private var inheritedChrome
    @Environment(\.font) private var font
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    nonisolated init(chrome: FieldChrome?, isActive: Bool, pointerStyle: PointerStyle?) { (self.chrome, self.isActive, self.pointerStyle) = (chrome, isActive, pointerStyle) }

    func body(content: Content) -> some View {
        let chrome = chrome ?? inheritedChrome
        let shape = theme.surfaceShape(.control)
        let border: (role: SolvedColorScheme.Role, width: CGFloat) =
            switch (chrome, validation.role) {
            case (.plain, _), (.glass, nil): (.borderSubtle, 0)
            case (.glass, let role?), (.outlined, let role?), (.inset, let role?): (role, theme.controls.validationBorderMultiplier)
            case (.outlined, nil): (.border, 1)
            case (.inset, nil): (.borderSubtle, 1)
            }

        content.focused($isFocused).focusEffectDisabled().font(font ?? theme.typography.body).foregroundStyle(.theme(isEnabled ? .primary : .disabled)).padding(.horizontal, theme.spacing.sm).padding(
            .vertical, theme.controls.fieldVerticalInset
        ).modifier(FieldFill(chrome: chrome, isFocused: isFocused || isActive, shape: shape)).hairlineBorder(.theme(border.role), in: shape, widthMultiplier: border.width).interactiveControl(
            validation: validation.status, pointerStyle: pointerStyle, in: shape
        ).anchorPreference(key: EditingRegionKey.self, value: .bounds) { isFocused ? $0 : nil }.modifier(FieldCaption())
    }
}

struct FieldCaption: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.fieldValidation.traits) private var validation

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            content.accessibilityCustomContent(
                AccessibilityCustomContentKey(LocalizedStringResource("Error", bundle: .module)), validation.status == .invalid ? validation.caption : nil, importance: .high)
            validation.caption.map { $0.font(theme.typography.caption).foregroundStyle(.theme(validation.role ?? .secondary)).transition(.opacity) }
        }
    }
}

private struct FieldFill: ViewModifier {
    let chrome: FieldChrome
    let isFocused: Bool
    let shape: ConcentricRectangle

    @Environment(\.theme) private var theme
    @Environment(\.focusRingWidth) private var focusRingWidth

    func body(content: Content) -> some View {
        let shadow = theme.field.insetShadow
        switch chrome {
        case .glass: content.surface(.field(isFocused: isFocused), in: shape)
        case .outlined: content.background(.theme(.surface), in: shape).overlay { ring }
        case .inset:
            content.background(theme.colors.canvas.swiftUIColor.shadow(.inner(color: theme.colors.shadow.swiftUIColor.opacity(shadow.opacity), radius: shadow.radius, y: shadow.yOffset)), in: shape)
                .overlay { ring }
        case .plain: content.contentShape(.interaction, shape).overlay { ring }
        }
    }

    private var ring: some View { shape.stroke(.theme(.accent), lineWidth: isFocused ? focusRingWidth : 0).allowsHitTesting(false).accessibilityHidden(true) }
}

public struct SearchField<Suggestions: View>: View {
    private let prompt: LocalizedStringResource
    @Binding private var text: String
    private let recents: Binding<RecentSearches>?
    private let clearsOnEscape: Bool
    private let suggestions: Suggestions?

    @Environment(\.theme) private var theme
    @FocusState private var isFocused: Bool

    public init(_ prompt: LocalizedStringResource? = nil, text: Binding<String>, recents: Binding<RecentSearches>? = nil, clearsOnEscape: Bool = true, @ViewBuilder suggestions: () -> Suggestions) {
        (self.prompt, _text, self.recents, self.clearsOnEscape, self.suggestions) = (prompt ?? .search, text, recents, clearsOnEscape, suggestions())
    }

    public var body: some View {
        HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            switch recents.flatMap({ recents in recents.wrappedValue.searches.isEmpty ? nil : recents }) {
            case let recents?:
                RecentSearchMenu(recents: recents) { search in
                    text = search
                    isFocused = true
                    record()
                }
            case nil: Image(systemName: "magnifyingglass").imageScale(.small).foregroundStyle(.theme(.secondary)).accessibilityHidden(true)
            }
            switch suggestions {
            case let suggestions?: field.textInputSuggestions { suggestions }
            case nil: field
            }
            FieldClearButton(LocalizedStringResource("Clear search", bundle: .module), isVisible: !text.isEmpty) {
                clear()
                isFocused = true
            }
        }.motionAnimation(.micro, value: text.isEmpty).fieldFrame()
    }

    private var field: some View {
        TextField(text: $text, prompt: Text(prompt)) { Text(prompt) }.textFieldStyle(.plain).focused($isFocused).accessibilityAddTraits(.isSearchField).onSubmit(record).onChange(of: isFocused) {
            _, isFocused in isFocused ? () : record()
        }.onExitCommand(perform: clearsOnEscape && !text.isEmpty ? clear : nil)
    }

    private func record() { recents?.wrappedValue.record(text, limit: theme.field.recentSearchLimit) }

    private func clear() {
        record()
        text = ""
    }
}

extension SearchField where Suggestions == Never {
    public init(_ prompt: LocalizedStringResource? = nil, text: Binding<String>, recents: Binding<RecentSearches>? = nil, clearsOnEscape: Bool = true) {
        (self.prompt, _text, self.recents, self.clearsOnEscape, suggestions) = (prompt ?? .search, text, recents, clearsOnEscape, nil)
    }
}

struct FieldClearButton: View {
    private let label: LocalizedStringResource
    private let isVisible: Bool
    private let action: () -> Void

    @Environment(\.configuredTheme.controls.fieldVerticalInset) private var inset

    init(_ label: LocalizedStringResource, isVisible: Bool = true, action: @escaping () -> Void) { (self.label, self.isVisible, self.action) = (label, isVisible, action) }

    var body: some View { isVisible ? IconButton(label, systemImage: "xmark.circle.fill", action: action).imageScale(.small).foregroundStyle(.theme(.muted)).padding(.vertical, -inset) : nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fieldChrome: FieldChrome = .glass }

extension KeyEquivalent {
    static let backspace = Self("\u{7F}")

    func listOffset(with modifiers: EventModifiers) -> Int? {
        switch (self, modifiers.isDisjoint(with: [.shift, .control, .option, .command])) {
        case (.upArrow, true): -1
        case (.downArrow, true): 1
        default: nil
        }
    }
}

extension TextFieldStyle where Self == FramedTextFieldStyle { public static var framed: Self { Self() } }

extension View {
    public nonisolated func fieldFrame(_ chrome: FieldChrome? = nil, isActive: Bool = false, pointerStyle: PointerStyle? = .horizontalText) -> some View {
        modifier(FieldFrame(chrome: chrome, isActive: isActive, pointerStyle: pointerStyle))
    }

    func onFieldKey(_ keys: Set<KeyEquivalent>, perform: @escaping (KeyPress) -> Bool) -> some View {
        onKeyPress(keys: keys, phases: [.down, .repeat]) { press in NSTextInputContext.current?.client.hasMarkedText() != true && perform(press) ? .handled : .ignored }
    }

    func onListStep(_ step: @escaping (Int) -> Bool) -> some View { onFieldKey([.upArrow, .downArrow]) { press in press.key.listOffset(with: press.modifiers).map(step) == true } }
}
