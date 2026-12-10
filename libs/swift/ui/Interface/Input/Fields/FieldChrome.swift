internal import Appearance
internal import Foundation
internal import Interaction
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldChrome: Hashable, CaseIterable, Sendable {
    case glass
    case outlined
    case inset
    case plain
}

// --- [MODELS] --------------------------------------------------------------------------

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
            .focusEffectDisabled()
            .modifier(FieldChromeModifier(validation: validation, chrome: chrome))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var fieldChrome: FieldChrome = .glass
}

extension View {
    public func fieldChrome(_ chrome: FieldChrome) -> some View {
        environment(\.fieldChrome, chrome)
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

// --- [COMPOSITION] ---------------------------------------------------------------------

struct FieldChromeModifier: ViewModifier {
    let validation: FieldValidation?
    let chrome: FieldChrome?
    let isFocusedOverride: Bool?
    let alwaysShowsFocus: Bool
    let cursor: CursorStyle?

    @Environment(\.theme) private var theme
    @Environment(\.fieldValidation) private var environmentValidation
    @Environment(\.fieldChrome) private var environmentChrome
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var environmentFocused

    nonisolated init(
        validation: FieldValidation? = nil,
        chrome: FieldChrome? = nil,
        isFocused: Bool? = nil,
        alwaysShowsFocus: Bool = false,
        cursor: CursorStyle? = .horizontalText,
    ) {
        self.validation = validation
        self.chrome = chrome
        isFocusedOverride = isFocused
        self.alwaysShowsFocus = alwaysShowsFocus
        self.cursor = cursor
    }

    func body(content: Content) -> some View {
        let activeValidation = validation ?? environmentValidation
        let activeChrome = chrome ?? environmentChrome
        let shape = theme.radii.concentricShape(tier: .control)
        let validationRole = activeValidation.borderRole
        let errorText: Text? = if case .invalid(let caption) = activeValidation { caption } else { nil }
        let borderRole: Palette.Role = validationRole ?? (activeChrome == .outlined ? .border : .borderSubtle)
        let width: CGFloat =
            switch (activeChrome, validationRole) {
                case (.plain, _), (.glass, nil): 0
                case (_, .some): 1.5
                case (.outlined, nil), (.inset, nil): 1
            }
        let base =
            content
            .font(theme.typography.body)
            .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
            .padding(.horizontal, theme.spacing.sm)
            .padding(.vertical, theme.spacing.xs + 2)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            Group {
                switch activeChrome {
                    case .glass:
                        base.surface(.field(), in: shape)
                    case .outlined, .inset:
                        base.background(shape.fill(activeChrome == .outlined ? theme.colors.surface : theme.colors.canvas))
                            .contentShape([.interaction, .focusEffect], shape)
                    case .plain:
                        base
                }
            }
            .hairlineBorder(theme.colors[borderRole], in: shape, widthMultiplier: width)
            .interactiveControl(validation: activeValidation.status, cursor: cursor, in: shape)
            .focusVisibleRing(isFocused: isFocusedOverride ?? environmentFocused, alwaysVisible: alwaysShowsFocus)
            .accessibilityCustomContent(
                AccessibilityCustomContentKey(LocalizedStringResource("Error", bundle: .module)),
                errorText,
                importance: .high,
            )

            ValidationCaption(validation: activeValidation)
        }
        .trackFocusModality()
    }
}

struct ValidationCaption: View {
    let validation: FieldValidation
    @Environment(\.theme) private var theme

    var body: some View {
        if let caption = validation.caption {
            caption
                .font(theme.typography.caption)
                .foregroundStyle(theme.colors[validation.captionRole])
                .transition(.opacity)
        }
    }
}

struct FieldClearButton: View {
    let label: LocalizedStringResource
    let action: @MainActor () -> Void
    @Environment(\.theme) private var theme
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(theme.typography.callout)
                .foregroundStyle(theme.colors.muted)
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .focusEffectDisabled()
        .focusVisibleRing(isFocused: isFocused, tier: .pill)
        .accessibilityLabel(Text(label))
    }
}
