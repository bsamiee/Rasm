internal import Algorithms
internal import CasePathsCore
internal import Color
internal import ColorStyles
internal import CoreText
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum EditedColor: Hashable {
    case role(SolvedColorScheme.Role)
    case token(ColorToken)

    var title: Text {
        switch self {
        case .role(let role): Text(role.title)
        case .token(let token): token.title.map { title in Text(title) } ?? Text(verbatim: token.name)
        }
    }

    func drawn(in palette: ResolvedPalette) -> (color: PerceptualColor, adjustment: ResolvedPalette.Adjustment?) {
        switch self {
        case .role(let role): (palette[role], palette.adjustments[role])
        case .token(let token): (palette[token], palette.adjustment(of: token))
        }
    }

    func options(in palette: ResolvedPalette, scheme: SolvedColorScheme) -> ColorOptions {
        let (ground, stated): (PerceptualColor, Contrast?) =
            switch self {
            case .role(let role): (palette[.canvas].withAlpha(1), scheme.configuration.contrast(of: role))
            case .token(let token): (palette.ground(of: token), token.requirement)
            }
        let required = stated?.promoted(for: Contrast.Preference(palette.appearance.contrast))
        return ColorOptions(backdrop: required == nil ? nil : ground, contrast: required ?? .text)
    }
}

public struct ThemeEditor<Preview: View>: View {
    @Environment(\.theme) private var inherited
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.accessibilityReduceTransparency) private var systemReducesTransparency
    @Environment(\.undoManager) private var undoManager

    @State private var layer: ThemeDocument.Appearance = .all
    @State private var edited: EditedColor = .role(.accent)
    @State private var fontRole: Typography.Role = .body
    @State private var reducesTransparency: Bool?
    @State private var saveRequest: UUID?
    @State private var saveError: (draft: ThemeDocument, error: InterfaceError)?

    private let session: ThemeEditorSession
    private let tokens: [ColorToken]
    private let preview: Preview

    public init(_ session: ThemeEditorSession, tokens: [ColorToken] = [], @ContentBuilder preview: () -> Preview) {
        self.session = session
        self.tokens = tokens
        self.preview = preview()
    }

    public init(_ session: ThemeEditorSession, tokens: [ColorToken] = []) where Preview == ThemePreview { self.init(session, tokens: tokens) { ThemePreview() } }

    private var appearance: (ColorScheme, ColorSchemeContrast) { layer.traits ?? (systemScheme, systemContrast) }

    private var transparency: Binding<Bool> { $reducesTransparency[default: systemReducesTransparency] }

    private var draft: Binding<ThemeDocument> { Binding(get: { session.draft }, set: { updated in session.edit(undoManager: undoManager) { $0 = updated } }) }

    public var body: some View {
        let (scheme, contrast) = appearance
        let error = session.validationError ?? saveError.flatMap { $0.draft == session.draft ? $0.error : nil }
        return HSplitView {
            editor
            preview.themeDocument(session).environment(\.colorScheme, scheme).environment(\._colorSchemeContrast, contrast).environment(\._accessibilityReduceTransparency, transparency.wrappedValue)
        }.safeAreaInset(edge: .bottom) {
            HStack(spacing: inherited.spacing.item) {
                error.map { error in Text(error.localizedDescription).font(inherited.typography.callout).foregroundStyle(inherited.colors.secondary) }
                Spacer()
                Button(LocalizedStringResource("Undo", bundle: .module), systemImage: "arrow.uturn.backward") { undoManager?.undo() }.disabled(undoManager?.canUndo != true)
                Button(LocalizedStringResource("Redo", bundle: .module), systemImage: "arrow.uturn.forward") { undoManager?.redo() }.disabled(undoManager?.canRedo != true)
                Button(LocalizedStringResource("Revert Changes", bundle: .module)) { session.discardChanges(undoManager: undoManager) }.disabled(!session.hasChanges || session.isSaving)
                Button(LocalizedStringResource("Save", bundle: .module)) { saveRequest = UUID() }.keyboardShortcut(.defaultAction).disabled(session.isSaving || saveRequest != nil)
            }.padding(inherited.spacing.contentPadding).background(.bar)
        }.onChange(of: session.validationError?.case) { previous, next in
            switch (previous, next) {
            case (let cleared?, nil) where saveError?.error.case == cleared: saveError = nil
            default: ()
            }
        }.task(id: saveRequest) {
            switch saveRequest {
            case nil: break
            case .some:
                let submitted = session.draft
                saveError = nil
                defer { saveRequest = nil }
                switch await Result(catching: { () async throws(InterfaceError) in try await session.save() }) {
                case .success: break
                case .failure(let error): saveError = (submitted, error)
                }
            }
        }
    }

    // --- [SECTIONS]

    private var editor: some View {
        let theme = session.preview?.applying(to: inherited) ?? inherited
        let followed = session.parent?.applying(to: inherited) ?? inherited
        return Form {
            identity
            palette(following: followed)
            colors(theme.colors)
            layout(theme, following: followed)
            typography(theme.typography, following: followed.typography)
        }.formStyle(.grouped)
    }

    private var identity: some View {
        let names = Dictionary(uniqueKeysWithValues: session.parentThemes.map { ($0.id, $0.name) })
        let retained = session.draft.parent.flatMap { parent in names[parent] == nil ? parent : nil }
        return Section {
            TextField(LocalizedStringResource("Name", bundle: .module), text: draft.name)
            InheritedPicker(LocalizedStringResource("Parent Theme", bundle: .module), selection: draft.parent, values: session.parentThemes.map(\.id) + [retained].compacted()) { id in
                Text(verbatim: names[id] ?? id.uuidString)
            }
        } header: {
            Text("Theme", bundle: .module)
        }
    }

    private func palette(following followed: Theme) -> some View {
        let isSolvedAnew = session.parent?.document.variant == nil && !session.draft.seeds.isEmpty
        let variant: SolvedColorScheme.Variant = isSolvedAnew ? .fidelity : followed.colors.standardScheme.configuration.variant
        let color = { (seed: ThemeDocument.Seed) in
            draft.seeds[dynamicMember: \.[seed]][default: session.preview?.document.seeds[seed] ?? SolvedColorScheme.default.configuration.seeds[keyPath: seed.path]]
        }
        return Section {
            InheritedPicker(LocalizedStringResource("Scheme", bundle: .module), selection: draft.variant, inherited: variant, values: SolvedColorScheme.Variant.allCases) { Text($0.title) }
            ForEach(ThemeDocument.Seed.allCases, id: \.self) { seed in ColorField(seed.title, color: color(seed), options: ColorOptions(supportsOpacity: false)) }
            Button(LocalizedStringResource("Reset Palette Seeds", bundle: .module)) { draft.seeds.wrappedValue = [:] }.disabled(session.draft.seeds.isEmpty)
        } header: {
            Text("Palette", bundle: .module)
        }
    }

    private func colors(_ palette: Palette) -> some View {
        let (scheme, contrast) = appearance
        let drawn = palette.resolved(for: scheme, contrast: contrast)
        let shown = (layer == .all ? ThemeDocument.Appearance.resolvedCases : [layer]).compactMap { appearance in
            appearance.traits.map { traits in (appearance: appearance, palette: palette.resolved(for: traits.scheme, contrast: traits.contrast)) }
        }
        let (color, adjustment) = edited.drawn(in: drawn)
        return Section {
            Picker(LocalizedStringResource("Appearance", bundle: .module), selection: $layer) {
                ForEach([.all] + ThemeDocument.Appearance.resolvedCases, id: \.self) { appearance in Text(appearance.title).tag(appearance) }
            }
            Toggle(LocalizedStringResource("Reduce Transparency", bundle: .module), isOn: transparency)
            Picker(LocalizedStringResource("Role", bundle: .module), selection: $edited) {
                ForEach(Array(chain(SolvedColorScheme.Role.allCases.map(EditedColor.role), tokens.map(EditedColor.token))), id: \.self) { choice in
                    Label {
                        choice.title
                    } icon: {
                        shown.contains { choice.drawn(in: $0.palette).adjustment != nil } ? Image(systemName: "circle.lefthalf.filled") : nil
                    }.tag(choice)
                }
            }
            ColorField(
                LocalizedStringResource("Color", bundle: .module), color: draft[dynamicMember: \.[edited, in: layer]][default: adjustment?.authored ?? color],
                options: edited.options(in: drawn, scheme: palette.standardScheme))
            ForEach(shown, id: \.appearance) { shown in edited.drawn(in: shown.palette).adjustment.map { adjustment in correction(adjustment, in: shown.appearance) } }
            Button(LocalizedStringResource("Reset Color", bundle: .module)) { draft.wrappedValue[edited, in: layer] = nil }.disabled(session.draft[edited, in: layer] == nil)
        } header: {
            Text("Colors", bundle: .module)
        }
    }

    private func correction(_ adjustment: ResolvedPalette.Adjustment, in appearance: ThemeDocument.Appearance) -> some View {
        let color = adjustment.solution.color
        return LabeledContent {
            HStack(spacing: inherited.spacing.item) {
                ColorChip(color: color).frame(width: inherited.colorEditor.swatchSize, height: inherited.colorEditor.swatchSize).accessibilityHidden(true)
                Button(LocalizedStringResource("Use This Color", bundle: .module)) { draft.wrappedValue[edited, in: appearance] = color }
            }
        } label: {
            Text("Drawn As", bundle: .module)
            Text(appearance.title)
            adjustment.solution.isMet ? nil : Text("No shade of this color is readable here.", bundle: .module)
        }
    }

    private func layout(_ theme: Theme, following followed: Theme) -> some View {
        let metrics = draft.metrics[omitting: MetricsOverride()]
        let density = session.parent?.document.metrics?.density ?? Density.allCases.first { density in density.metrics == (followed.spacing, followed.radii) }
        return Section {
            InheritedPicker(LocalizedStringResource("Density", bundle: .module), selection: metrics.density, inherited: density, values: Density.allCases) { Text($0.title) }
            ForEach(Self.metricFields, id: \.1) { title, field, resolved in
                number(title, selection: metrics[dynamicMember: field], inherited: Double(theme[keyPath: resolved]), number: { Double($0) }, value: { $0 < 0 ? nil : CGFloat($0) })
            }
            ForEach(CornerRadii.Tier.allCases, id: \.self) { tier in
                number(tier.title, selection: metrics.radii[dynamicMember: \.[tier]], inherited: Double(theme.radii[tier]), number: { Double($0) }, value: { $0 < 0 ? nil : CGFloat($0) })
            }
        } header: {
            Text("Layout", bundle: .module)
        }
    }

    private func typography(_ typography: Typography, following followed: Typography) -> some View {
        let own = draft.typography[omitting: Typography()]
        let range = Typography.Scale.range
        return Section {
            number(
                LocalizedStringResource("Type Scale", bundle: .module), selection: own.scale, inherited: typography.scale?.rawValue ?? 1, number: \.rawValue, value: Typography.Scale.init(rawValue:)
            ).help(Text("Allowed scale is \(range.lowerBound, format: .number) to \(range.upperBound, format: .number)", bundle: .module))
            styleFields(own.styles, preview: typography, following: followed)
        } header: {
            Text("Typography", bundle: .module)
        }
    }

    // --- [FIELDS]

    private static var metricFields: [(LocalizedStringResource, WritableKeyPath<MetricsOverride, CGFloat?>, KeyPath<Theme, CGFloat>)] {
        [
            (LocalizedStringResource("Item Spacing", bundle: .module), \.itemSpacing, \.spacing.item),
            (LocalizedStringResource("Content Padding", bundle: .module), \.contentPadding, \.spacing.contentPadding)
        ]
    }

    private func number<Value: Equatable & Sendable>(
        _ title: LocalizedStringResource, selection: Binding<Value?>, inherited: Double, number: @escaping @Sendable (Value) -> Double, value: @escaping @Sendable (Double) -> Value?
    ) -> some View {
        let input = Binding(get: { selection.wrappedValue.map(number) ?? inherited }, set: { selection.wrappedValue = value($0) ?? selection.wrappedValue })
        return LabeledContent(title) {
            HStack {
                TextField(title, value: input, format: .number).labelsHidden()
                Button {
                    selection.wrappedValue = nil
                } label: {
                    Label {
                        Text("Reset \(Text(title))", bundle: .module)
                    } icon: {
                        Image(systemName: "arrow.uturn.backward")
                    }.labelStyle(.iconOnly)
                }.buttonStyle(.borderless).disabled(selection.wrappedValue == nil).help(Text("Reset \(Text(title))", bundle: .module))
            }
        }
    }

    private func styleFields(_ styles: Binding<[Typography.Role: Typography.Style]>, preview: Typography, following followed: Typography) -> some View {
        let role = fontRole
        let style = styles[dynamicMember: \.[role]][omitting: Typography.Style()]
        let installed = InstalledFonts.shared.names(for: role).map(Typography.Face.custom(postScriptName:))
        let faces = Array(chain(chain([Typography.Face.system], installed), [style.wrappedValue.face].compacted()).uniqued())
        let named: [AttributedString.LineHeight] = [.variable, .tight, .normal, .loose]
        let heights = Array(chain(named, [style.wrappedValue.lineHeight].compacted()).uniqued())
        return Group {
            Picker(LocalizedStringResource("Text Role", bundle: .module), selection: $fontRole) { ForEach(Typography.Role.allCases, id: \.self) { Text($0.title).tag($0) } }
            InheritedPicker(LocalizedStringResource("Font Face", bundle: .module), selection: style.face, inherited: followed.styles[role]?.face ?? .system, values: faces) { face in
                switch face {
                case .system: Text("System", bundle: .module)
                case .custom(let name): Text(verbatim: name)
                }
            }
            InheritedPicker(LocalizedStringResource("Weight", bundle: .module), selection: style.weight, inherited: followed.styles[role]?.weight, values: Typography.Weight.allCases) { weight in
                Text(weight.rawValue, format: .number).fontWeight(weight.fontWeight)
            }
            number(LocalizedStringResource("Tracking", bundle: .module), selection: style.tracking, inherited: preview.styles[role]?.tracking ?? 0, number: \.self, value: { $0 })
            InheritedPicker(LocalizedStringResource("Line Height", bundle: .module), selection: style.lineHeight, inherited: followed.styles[role]?.lineHeight, values: heights) { Text($0.title) }
            Text("The quick brown fox jumps over the lazy dog.", bundle: .module).textRole(role).environment(\.configuredTheme.typography, preview)
        }
    }
}

public struct ThemePreview: View {
    @Environment(\.theme) private var theme
    @State private var text = ""

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.section) {
            card
            HStack(spacing: theme.spacing.item) {
                ForEach([SolvedColorScheme.Role.accent, .success, .warning, .destructive, .info], id: \.self) { role in Badge(role.title, tone: role, showsStatusDot: true) }
            }
            HStack(spacing: theme.spacing.section) {
                ForEach(Elevation.Level.allCases, id: \.self) { level in
                    SwiftUI.Color.clear.frame(width: theme.spacing.xxl, height: theme.spacing.xxl).surface(.opaque(.panel), in: theme.surfaceShape(.card), elevation: level)
                }
            }.accessibilityHidden(true)
        }.foregroundStyle(theme.colors.primary).padding(theme.spacing.section).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(theme.colors.canvas)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            HStack(spacing: theme.spacing.item) {
                VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                    Text("Theme Preview", bundle: .module).textRole(.headline)
                    Text("Secondary text", bundle: .module).textRole(.callout).foregroundStyle(theme.colors.secondary)
                }
                Spacer()
                Badge(LocalizedStringResource("Selected", bundle: .module), tone: .accent, isSelected: true)
            }
            TextField(LocalizedStringResource("Field", bundle: .module), text: $text).textFieldStyle(.framed)
            HStack(spacing: theme.spacing.item) {
                Button(LocalizedStringResource("Continue", bundle: .module)) {}.actionPresentation(ActionPresentation(prominence: .prominent))
                Button(LocalizedStringResource("Cancel", bundle: .module)) {}
                Button(LocalizedStringResource("Delete", bundle: .module), role: .destructive) {}
                Button(LocalizedStringResource("Disabled", bundle: .module)) {}.disabled(true)
            }.buttonStyle(.surface)
        }.padding(theme.spacing.contentPadding).surface(.panel, in: theme.surfaceShape(.panel))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ThemeDocument {
    fileprivate subscript(color: EditedColor, in appearance: Appearance) -> PerceptualColor? {
        get {
            switch color {
            case .role(let role): colors[appearance]?[role]
            case .token(let token): tokens[appearance]?[token.name]
            }
        }
        set {
            switch color {
            case .role(let role):
                colors[appearance, default: [:]][role] = newValue
                colors = colors.filter { layer in !layer.value.isEmpty }
            case .token(let token):
                tokens[appearance, default: [:]][token.name] = newValue
                tokens = tokens.filter { layer in !layer.value.isEmpty }
            }
        }
    }
}

extension AttributedString.LineHeight {
    fileprivate var title: LocalizedStringResource {
        let title: String.LocalizationValue =
            switch self {
            case .variable: "Variable"
            case .tight: "Tight"
            case .normal: "Normal"
            case .loose: "Loose"
            default: "Custom"
            }
        return LocalizedStringResource(title, bundle: .module)
    }
}

extension Density {
    fileprivate var title: LocalizedStringResource {
        let title: String.LocalizationValue =
            switch self {
            case .compact: "Compact"
            case .regular: "Regular"
            case .comfortable: "Comfortable"
            }
        return LocalizedStringResource(title, bundle: .module)
    }
}

extension CornerRadii.Tier {
    fileprivate var title: LocalizedStringResource {
        let title: String.LocalizationValue =
            switch self {
            case .control: "Control Corners"
            case .card: "Card Corners"
            case .panel: "Panel Corners"
            case .sheet: "Sheet Corners"
            case .pill: "Pill Corners"
            }
        return LocalizedStringResource(title, bundle: .module)
    }
}

extension ThemeDocument.Seed {
    fileprivate var title: LocalizedStringResource {
        let title: String.LocalizationValue =
            switch self {
            case .light: "Light Seed"
            case .dark: "Dark Seed"
            case .accent: "Accent Seed"
            case .success: "Success Seed"
            case .warning: "Warning Seed"
            case .destructive: "Destructive Seed"
            case .info: "Information Seed"
            }
        return LocalizedStringResource(title, bundle: .module)
    }
}

extension SolvedColorScheme.Role {
    fileprivate var title: LocalizedStringResource {
        let title: String.LocalizationValue =
            switch self {
            case .canvas: "Canvas"
            case .surface: "Surface"
            case .panel: "Panel"
            case .overlay: "Overlay"
            case .raisedSurface: "Raised Surface"
            case .disabledSurface: "Disabled Surface"
            case .hover: "Hover"
            case .pressed: "Pressed"
            case .highlight: "Highlight"
            case .selected: "Selected"
            case .destructiveSurface: "Destructive Surface"
            case .primary: "Primary Text"
            case .secondary: "Secondary Text"
            case .muted: "Muted Text"
            case .accent: "Accent"
            case .success: "Success"
            case .warning: "Warning"
            case .destructive: "Destructive"
            case .info: "Information"
            case .disabled: "Disabled Text"
            case .controlBorder: "Control Border"
            case .borderFocused: "Focused Border"
            case .borderAccent: "Accent Border"
            case .borderDestructive: "Destructive Border"
            case .primaryForeground: "Text on Primary"
            case .primaryHover: "Primary, Hovered"
            case .primaryPressed: "Primary, Pressed"
            case .accentForeground: "Text on Accent"
            case .accentHover: "Accent, Hovered"
            case .accentPressed: "Accent, Pressed"
            case .destructiveForeground: "Text on Destructive"
            case .destructiveHover: "Destructive, Hovered"
            case .destructivePressed: "Destructive, Pressed"
            case .borderSubtle: "Subtle Border"
            case .border: "Border"
            case .scrim: "Scrim"
            case .shadow: "Shadow"
            }
        return LocalizedStringResource(title, bundle: .module)
    }
}

extension SolvedColorScheme.Variant {
    fileprivate var title: LocalizedStringResource {
        let title: String.LocalizationValue =
            switch self {
            case .fidelity: "Fidelity"
            case .tonal: "Tonal"
            case .vibrant: "Vibrant"
            case .monochrome: "Monochrome"
            }
        return LocalizedStringResource(title, bundle: .module)
    }
}

extension ThemeDocument.Appearance {
    fileprivate var title: LocalizedStringResource {
        let title: String.LocalizationValue =
            switch self {
            case .all: "All Appearances"
            case .light: "Light"
            case .dark: "Dark"
            case .lightIncreasedContrast: "Light with Increased Contrast"
            case .darkIncreasedContrast: "Dark with Increased Contrast"
            }
        return LocalizedStringResource(title, bundle: .module)
    }
}

extension Typography.Role {
    fileprivate var title: LocalizedStringResource {
        let title: String.LocalizationValue =
            switch self {
            case .largeTitle: "Large Title"
            case .title: "Title"
            case .title2: "Title 2"
            case .title3: "Title 3"
            case .headline: "Headline"
            case .subheadline: "Subheadline"
            case .body: "Body"
            case .callout: "Callout"
            case .footnote: "Footnote"
            case .caption: "Caption"
            case .caption2: "Caption 2"
            case .reading: "Reading"
            case .code: "Code"
            }
        return LocalizedStringResource(title, bundle: .module)
    }
}
