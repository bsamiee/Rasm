internal import Appearance
internal import Foundation
internal import Interaction
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldChrome: Hashable, CaseIterable, Sendable {
    case glass
    case outlined
    case inset
    case plain
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fieldChrome: FieldChrome = .glass }

extension TextFieldStyle where Self == FramedTextFieldStyle { public static var framed: Self { Self() } }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FramedTextFieldStyle: TextFieldStyle, Sendable {
    // swift-format-ignore: NoLeadingUnderscores
    public func _body(configuration: TextField<Self._Label>) -> some View { configuration.textFieldStyle(.plain).focusEffectDisabled().modifier(FieldChromeModifier()) }
}

struct FieldChromeModifier: ViewModifier {
    var validation: FieldValidation?
    var chrome: FieldChrome?
    var isFocused: Bool?
    var alwaysShowsFocus = false
    var cursor: CursorStyle? = .horizontalText

    @Environment(\.theme) private var theme
    @Environment(\.fieldValidation) private var inheritedValidation
    @Environment(\.fieldChrome) private var inheritedChrome
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var inheritedFocus

    func body(content: Content) -> some View {
        let (status, caption, role) = (validation ?? inheritedValidation).traits
        let chrome = self.chrome ?? inheritedChrome
        let shape = theme.radii.concentricShape(tier: .control)
        let error = status == .invalid ? caption : nil
        let border: (role: Palette.Role, width: CGFloat) =
            switch (chrome, role) {
            case (.plain, _), (.glass, nil): (.borderSubtle, 0)
            case (_, let role?): (role, 1.5)
            case (.outlined, nil): (.border, 1)
            case (.inset, nil): (.borderSubtle, 1)
            }
        let field = content.font(theme.typography.body).foregroundStyle(theme.colors[isEnabled ? .primary : .disabled]).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs + 2)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            Group {
                switch chrome {
                case .glass: field.surface(.field(), in: shape)
                case .outlined, .inset: field.background(theme.colors[chrome == .outlined ? .surface : .canvas], in: shape).contentShape([.interaction, .focusEffect], shape)
                case .plain: field
                }
            }.hairlineBorder(theme.colors[border.role], in: shape, widthMultiplier: border.width).interactiveControl(validation: status, cursor: cursor, in: shape).focusVisibleRing(
                isFocused: isFocused ?? inheritedFocus, alwaysVisible: alwaysShowsFocus
            ).accessibilityCustomContent(AccessibilityCustomContentKey(LocalizedStringResource("Error", bundle: .module)), error, importance: .high)

            caption.map { text in text.font(theme.typography.caption).foregroundStyle(theme.colors[role ?? .secondary]).transition(.opacity) }
        }.trackFocusModality()
    }
}

struct FieldClearButton: View {
    let label: LocalizedStringResource
    let action: @MainActor () -> Void
    @Environment(\.theme) private var theme
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(label, systemImage: "xmark.circle.fill", action: action).labelStyle(.iconOnly).buttonStyle(.plain).font(theme.typography.callout).foregroundStyle(theme.colors.muted).focused($isFocused)
            .focusEffectDisabled().focusVisibleRing(isFocused: isFocused, tier: .pill)
    }
}
