internal import AppKit
internal import Color
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldChrome: Hashable, CaseIterable, Sendable { case glass, outlined, inset, plain }

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct FieldMetrics: Equatable, Sendable {
    public var spacing: CGFloat?
    public var horizontalInset: CGFloat?
    public var corners: CornerRadii.Tier = .control
    public var compactChrome: FieldChrome = .inset
    public var panelSurface: SurfaceStyle.Tier? = .panel
    public var insetShadow: Elevation.Shadow = .init(radius: 2, yOffset: 1, opacity: 0.2)
    public var codeCellSpacing: CGFloat?
    public var codeCellInset: CGFloat = 4
    public var recentSearchLimit: Int = 10
}

public struct FramedTextFieldStyle: TextFieldStyle, Sendable { public func _body(configuration: TextField<Self._Label>) -> some View { configuration.textFieldStyle(.plain).fieldFrame() } }

public struct SearchField<Suggestions: View>: View {
    private let prompt: LocalizedStringResource

    @Binding private var text: String

    private let recents: Binding<RecentSearches>?
    private let clearsOnEscape: Bool
    private let suggestions: Suggestions?

    @Environment(\.theme) private var theme

    @FocusState private var isFocused: Bool

    public init(_ prompt: LocalizedStringResource? = nil, text: Binding<String>, recents: Binding<RecentSearches>? = nil, clearsOnEscape: Bool = true, @ContentBuilder suggestions: () -> Suggestions) {
        (self.prompt, _text, self.recents, self.clearsOnEscape, self.suggestions) = (prompt ?? .search, text, recents, clearsOnEscape, suggestions())
    }

    public var body: some View {
        SearchLocaleReader { locale in
            let limit = theme.field.recentSearchLimit
            let record: () -> Void = { recents?.wrappedValue.record(text, limit: limit, locale: locale) }
            let clear = {
                record()
                text = ""
            }
            let history = RecentSearches.distinct(recents?.wrappedValue.searches ?? [], limit: limit, locale: locale)
            HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
                RecentSearchMenu(searches: history, clear: { recents?.wrappedValue.clear() }) { search in
                    (text, isFocused) = (search, true)
                    record()
                }
                let field = TextField(text: $text, prompt: Text(prompt)) { Text(prompt) }.textFieldStyle(.plain).focused($isFocused).accessibilityAddTraits(.isSearchField).onSubmit(record).onChange(
                    of: isFocused, record
                ).onExitCommand(perform: clearsOnEscape && !text.isEmpty ? clear : nil)
                switch suggestions {
                case let suggestions?: field.textInputSuggestions { suggestions }
                case nil: field
                }
                FieldClearButton(LocalizedStringResource.clearSearch, isVisible: !text.isEmpty) {
                    clear()
                    isFocused = true
                }
            }.motionAnimation(.micro, value: text.isEmpty).fieldFrame()
        }
    }
}

extension SearchField where Suggestions == Never {
    public init(_ prompt: LocalizedStringResource? = nil, text: Binding<String>, recents: Binding<RecentSearches>? = nil, clearsOnEscape: Bool = true) {
        (self.prompt, _text, self.recents, self.clearsOnEscape, suggestions) = (prompt ?? .search, text, recents, clearsOnEscape, nil)
    }
}

struct EditingRegionKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

struct FieldCaption: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.fieldValidation.traits) private var validation

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            let invalid = validation.status == .invalid
            let key = AccessibilityCustomContentKey(invalid ? LocalizedStringResource.error : .warning)
            content.accessibilityCustomContent(key, validation.caption, importance: invalid ? .high : .default)
            validation.caption.map { $0.font(theme.typography.caption).foregroundStyle(.theme(validation.role ?? .secondary)).transition(.opacity) }
        }
    }
}

struct FieldClearButton: View {
    private let label: LocalizedStringResource
    private let isVisible: Bool
    private let action: @MainActor () -> Void

    @Environment(\.configuredTheme.controls.fieldVerticalInset) private var inset

    init(_ label: LocalizedStringResource, isVisible: Bool = true, action: @escaping @MainActor () -> Void) { (self.label, self.isVisible, self.action) = (label, isVisible, action) }

    var body: some View { isVisible ? IconButton(Text(label), icon: .system("xmark.circle.fill"), action: action).imageScale(.small).foregroundStyle(.theme(.muted)).padding(.vertical, -inset) : nil }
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
        let shape = theme.surfaceShape(theme.field.corners)
        let focused = isFocused || isActive
        let border: (role: SolvedColorScheme.Role, width: CGFloat) =
            switch (chrome, validation.role) {
            case (.plain, _), (.glass, nil): (.borderSubtle, 0)
            case (.glass, let role?), (.outlined, let role?), (.inset, let role?): (role, theme.controls.validationBorderMultiplier)
            case (.outlined, nil): (.border, 1)
            case (.inset, nil): (.borderSubtle, 1)
            }

        let field = content.focused($isFocused).focusEffectDisabled().font(font ?? theme.typography.body).foregroundStyle(.theme(isEnabled ? .primary : .disabled)).padding(
            .horizontal, theme.field.horizontalInset ?? theme.spacing.sm
        ).padding(.vertical, theme.controls.fieldVerticalInset)
        filled(field, chrome: chrome, isFocused: focused, in: shape).focusVisibleRing(isFocused: focused && chrome != .glass, in: shape, alwaysVisible: true).hairlineBorder(
            .theme(border.role), in: shape, widthMultiplier: border.width
        ).interactiveControl(validation: validation.status, pointerStyle: pointerStyle, in: shape).anchorPreference(key: EditingRegionKey.self, value: .bounds) { isFocused ? $0 : nil }.modifier(
            FieldCaption())
    }

    @ContentBuilder private func filled(_ content: some View, chrome: FieldChrome, isFocused: Bool, in shape: ConcentricRectangle) -> some View {
        switch chrome {
        case .glass: content.surface(.field(isFocused: isFocused), in: shape)
        case .outlined: content.background(.theme(.surface), in: shape)
        case .inset:
            let shadow = theme.field.insetShadow
            content.background(
                theme.colors.canvas.swiftUIColor.shadow(.inner(color: theme.colors[shadow.role].swiftUIColor.opacity(shadow.opacity), radius: shadow.radius, x: shadow.xOffset, y: shadow.yOffset)),
                in: shape)
        case .plain: content.contentShape(.interaction, shape)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fieldChrome: FieldChrome = .glass }

extension FocusState.Binding {
    @MainActor func matching<ID: Hashable>(_ id: ID) -> SwiftUI.Binding<Bool> where Value == ID? {
        SwiftUI.Binding(get: { @MainActor in wrappedValue == id }, set: { @MainActor in wrappedValue[equals: id] = $0 })
    }
}

extension KeyEquivalent {
    package static let backspace = Self("\u{7F}")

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

    public func onFieldKey(_ keys: Set<KeyEquivalent>, phases: KeyPress.Phases = [.down, .repeat], perform: @escaping (KeyPress) -> Bool) -> some View {
        onKeyPress(keys: keys, phases: phases) { press in !NSTextInputContext.isComposing && perform(press) ? .handled : .ignored }
    }
}
