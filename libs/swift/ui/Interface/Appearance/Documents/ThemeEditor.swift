internal import Accessibility
internal import Algorithms
internal import Color
internal import CoreText
internal import Encoding
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ThemeEditor<Preview: View>: View {
    @Environment(\.theme) private var inherited
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.accessibilityReduceTransparency) private var systemReducesTransparency
    @Environment(\.undoManager) private var undoManager
    @Environment(\.locale) private var locale

    @State private var layer: ThemeDocument.Appearance = .all
    @State private var edited: EditedColor = .role(.accent)
    @State private var fontRole: Typography.Role = .body
    @State private var reducesTransparency: Bool?
    @State private var previewTheme = ChangedTheme()

    private let session: ThemeEditorSession
    private let tokens: [ColorToken]
    private let preview: Preview

    public init(_ session: ThemeEditorSession, tokens: [ColorToken] = [], @ContentBuilder preview: () -> Preview) {
        self.session = session
        self.tokens = tokens
        self.preview = preview()
    }

    public init(_ session: ThemeEditorSession, tokens: [ColorToken] = []) where Preview == ThemePreview { self.init(session, tokens: tokens) { ThemePreview() } }

    private var appearance: (scheme: ColorScheme, contrast: ColorSchemeContrast) { layer.traits ?? (systemScheme, systemContrast) }
    private var transparency: Binding<Bool> { $reducesTransparency[default: systemReducesTransparency] }
    private var draft: Binding<ThemeDocument> {
        Binding(get: { session.draft }, set: { updated in session.edit(String(localized: "Theme", bundle: .module, locale: locale), undoManager: undoManager) { $0 = updated } })
    }

    public var body: some View {
        let split = HSplitView {
            editor
            preview.themeDocument(session).transformEnvironment(\.self) { environment in environment.show(appearance, reducesTransparency: transparency.wrappedValue) }
        }
        return split.safeAreaBar(edge: .bottom, spacing: 0) { ThemeEditorFooter(session: session).id(ObjectIdentifier(session)) }
    }

    // --- [SECTIONS]

    private var editor: some View {
        let theme = previewTheme.applying({ theme in theme = session.preview?.applying(to: theme) ?? theme }, to: inherited)
        let followed = session.parent?.applying(to: inherited) ?? inherited
        return Form {
            identity
            palette(following: followed)
            ThemeColorSection(draft: draft, layer: $layer, edited: $edited, transparency: transparency, theme: theme, appearance: appearance, tokens: tokens)
            layout(following: followed)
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
            ForEach(ThemeDocument.Seed.allCases, id: \.self) { seed in ColorField(seed.title, color: color(seed), options: ColorOptions(supportsOpacity: false)).editCommit(.atEnd).undoable(nil) }
            ForEach(session.checkedPreview?.solvedPalette?.standardScheme.statusFindings ?? [], id: \.self, content: StatusFinding.init)
            Button(LocalizedStringResource("Reset Palette Seeds", bundle: .module)) { draft.seeds.wrappedValue = [:] }.disabled(session.draft.seeds.isEmpty)
        } header: {
            Text("Palette", bundle: .module)
        }
    }

    private func layout(following followed: Theme) -> some View {
        let metrics = draft.metrics[omitting: MetricsOverride()]
        let density = session.parent?.document.metrics?.density ?? Density.allCases.first { density in density.metrics == (followed.spacing, followed.radii) }
        var base = inherited
        base.apply(MetricsOverride(density: metrics.wrappedValue.density).merging(over: session.parent?.document.metrics))
        return Section {
            InheritedPicker(LocalizedStringResource("Density", bundle: .module), selection: metrics.density, inherited: density, values: Density.allCases) { Text($0.title) }
            number(LocalizedStringResource("Item Spacing", bundle: .module), selection: metrics.itemSpacing, inherited: base.spacing.item)
            number(LocalizedStringResource("Content Padding", bundle: .module), selection: metrics.contentPadding, inherited: base.spacing.contentPadding)
            ForEach(CornerRadii.Tier.allCases, id: \.self) { tier in number(tier.title, selection: metrics.radii[dynamicMember: \.[tier]], inherited: base.radii[tier]) }
        } header: {
            Text("Layout", bundle: .module)
        }
    }

    private func typography(_ typography: Typography, following followed: Typography) -> some View {
        let own = draft.typography[omitting: Typography()]
        let range = Typography.Scale.range
        return Section {
            number(LocalizedStringResource("Type Scale", bundle: .module), selection: own.scale.factor, inherited: followed.scale?.rawValue ?? 1, range: range).help(
                Text("Allowed scale is \(range.lowerBound, format: .number) to \(range.upperBound, format: .number)", bundle: .module))
            number(LocalizedStringResource("Stacked Layout Scale", bundle: .module), selection: own.ownStackingScale, inherited: followed.stackingScale)
            number(LocalizedStringResource("Large Control Scale", bundle: .module), selection: own.ownLargeControlScale, inherited: followed.largeControlScale)
            number(LocalizedStringResource("Minimum Point Size", bundle: .module), selection: own.ownMinimumPointSize, inherited: followed.minimumPointSize)
            styleFields(own.styles, preview: typography, following: followed)
        } header: {
            Text("Typography", bundle: .module)
        }
    }

    // --- [CONTROLS]

    private func number<Value: BinaryFloatingPoint & Sendable>(
        _ title: LocalizedStringResource, selection: Binding<Value?>, inherited: Value, range: ClosedRange<Double> = 0 ... .infinity
    ) -> some View {
        let input = Binding<Double?>(get: { selection.wrappedValue.map { Double($0) } }, set: { selection.wrappedValue = $0.map { Value($0) } })
        let reset = Text("Reset \(Text(title))", bundle: .module)
        return LabeledContent(title) {
            HStack {
                NumberField(title, value: input, scale: NumericScale(in: range, neutral: Double(inherited)), prompt: Text(Double(inherited), format: .number)).labelsHidden().editCommit(.atEnd)
                    .undoable(nil)
                Button {
                    selection.wrappedValue = nil
                } label: {
                    Label {
                        reset
                    } icon: {
                        Image(systemName: "arrow.uturn.backward")
                    }.labelStyle(.iconOnly)
                }.buttonStyle(.borderless).disabled(selection.wrappedValue == nil).help(reset)
            }
        }
    }

    private func styleFields(_ styles: Binding<[Typography.Role: Typography.Style]>, preview: Typography, following followed: Typography) -> some View {
        let role = fontRole
        let style = styles[dynamicMember: \.[role]][omitting: Typography.Style()]
        let installed = InstalledFonts.shared.names(for: role, in: locale).map(Typography.Face.custom(postScriptName:))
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
            number(LocalizedStringResource("Tracking", bundle: .module), selection: style.tracking, inherited: followed.styles[role]?.tracking ?? 0, range: -.infinity ... .infinity)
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
            FlowLayout(spacing: theme.spacing.item) {
                ForEach([SolvedColorScheme.Role.accent, .success, .warning, .destructive, .info], id: \.self) { role in Badge(role.title, tone: role, showsStatusDot: true) }
            }
            FlowLayout(spacing: theme.spacing.section) {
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
            FlowLayout(spacing: theme.spacing.item) {
                Button(LocalizedStringResource("Continue", bundle: .module)) {}.actionPresentation(ActionPresentation(prominence: .prominent))
                Button(LocalizedStringResource("Cancel", bundle: .module)) {}
                Button(LocalizedStringResource("Delete", bundle: .module), role: .destructive) {}
                Button(LocalizedStringResource("Disabled", bundle: .module)) {}.disabled(true)
            }.buttonStyle(.surface)
        }.padding(theme.spacing.contentPadding).surface(.panel, in: theme.surfaceShape(.panel))
    }
}

private struct ThemeEditorFooter: View {
    let session: ThemeEditorSession

    @Environment(\.theme) private var theme
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let error = session.validationError ?? session.saveError
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            error.map { Text(verbatim: $0.localizedDescription).font(theme.typography.callout).foregroundStyle(theme.colors.secondary) }
            FlowLayout(horizontalAlignment: .trailing, spacing: theme.spacing.item) {
                Button(LocalizedStringResource("Undo", bundle: .module), systemImage: "arrow.uturn.backward") { undoManager?.undo() }.disabled(undoManager?.canUndo != true)
                Button(LocalizedStringResource("Redo", bundle: .module), systemImage: "arrow.uturn.forward") { undoManager?.redo() }.disabled(undoManager?.canRedo != true)
                Button(LocalizedStringResource("Revert Changes", bundle: .module)) { session.discardChanges(undoManager: undoManager) }.disabled(!session.hasChanges || session.isSaving)
                AsyncActionButton(LocalizedStringResource("Save", bundle: .module), concurrency: .ignoreWhileRunning, cancelsOnDisappear: false) {
                    _ = await Result { () async throws(InterfaceError) in try await session.save() }
                }.keyboardShortcut(.defaultAction).disabled(session.isSaving)
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }.padding(theme.spacing.contentPadding).onChange(of: error?.reason, initial: true) {
            switch error {
            case let error?: AccessibilityNotification.Announcement(error.localizedDescription).post()
            case nil: ()
            }
        }
    }
}

private struct StatusFinding: View {
    let finding: SolvedColorScheme.Finding

    var body: some View {
        switch (finding.target, finding.shortfall) {
        case (.role(let role), .distinction(let other, let measured, let minimum)):
            LabeledContent {
                Text("\(Text(measured, format: .number.precision(.fractionLength(2)))) of \(Text(minimum, format: .number.precision(.fractionLength(2))))", bundle: .module).monospacedDigit()
            } label: {
                Label {
                    Text("\(Text(role.title)) looks like \(Text(other.title))", bundle: .module)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                Text(finding.mode == .dark ? AppearanceChoice.dark.title : AppearanceChoice.light.title)
            }
        case (_, _): EmptyView()
        }
    }
}

private struct ThemeColorSection: View {
    let draft: Binding<ThemeDocument>
    let layer: Binding<ThemeDocument.Appearance>
    let edited: Binding<EditedColor>
    let transparency: Binding<Bool>
    let theme: Theme
    let appearance: (scheme: ColorScheme, contrast: ColorSchemeContrast)
    let tokens: [ColorToken]

    @Environment(\.self) private var environment

    var body: some View {
        let layers = layer.wrappedValue == .all ? ThemeDocument.Appearance.resolvedCases : [layer.wrappedValue]
        let choice = edited.wrappedValue
        let named = tokens.uniqued().map(EditedColor.token)
        let choices = chain(SolvedColorScheme.Role.allCases.map(EditedColor.role), named)
        let shown = layers.compactMap { layer in
            layer.traits.map { traits in
                var drawing = environment
                drawing.show(traits, reducesTransparency: transparency.wrappedValue)
                drawing.theme = theme
                let palette = drawing.resolvedPalette
                let selected = choice.drawn(from: palette, in: drawing)
                let adjusted = Set(palette.adjustments.keys.map(EditedColor.role)).union(
                    named.filter { item in (item == choice ? selected : item.drawn(from: palette, in: drawing)).adjustment != nil })
                return (appearance: layer, selected: selected, adjusted: adjusted)
            }
        }
        let active = ThemeDocument.Appearance(scheme: appearance.scheme, contrast: appearance.contrast)
        let selected = shown.first { $0.appearance == active }?.selected
        Section {
            Picker(LocalizedStringResource("Appearance", bundle: .module), selection: layer) {
                ForEach(ThemeDocument.Appearance.allCases, id: \.self) { appearance in Text(appearance.title).tag(appearance) }
            }
            Toggle(LocalizedStringResource("Reduce Transparency", bundle: .module), isOn: transparency)
            Picker(LocalizedStringResource("Role", bundle: .module), selection: edited) {
                ForEach(choices, id: \.self) { choice in
                    let adjusted = shown.contains { $0.adjusted.contains(choice) }
                    Label {
                        choice.title
                    } icon: {
                        adjusted ? Image(systemName: "circle.lefthalf.filled") : nil
                    }.accessibilityValue(Text("Adjusted for Contrast", bundle: .module), isEnabled: adjusted).tag(choice)
                }
            }
            selected.map { selected in
                ColorField(
                    LocalizedStringResource("Color", bundle: .module), color: draft[dynamicMember: \.[choice, in: layer.wrappedValue]][default: selected.adjustment?.authored ?? selected.color],
                    options: selected.options
                ).editCommit(.atEnd).undoable(nil)
            }
            ForEach(shown, id: \.appearance) { result in result.selected.adjustment.map { adjustment in correction(adjustment, in: result.appearance) } }
            Button(LocalizedStringResource("Reset Color", bundle: .module)) { draft.wrappedValue[choice, in: layer.wrappedValue] = nil }.disabled(
                draft.wrappedValue[choice, in: layer.wrappedValue] == nil)
        } header: {
            Text("Colors", bundle: .module)
        }
    }

    private func correction(_ adjustment: ResolvedPalette.Adjustment, in appearance: ThemeDocument.Appearance) -> some View {
        let color = adjustment.solution.color
        return LabeledContent {
            HStack(spacing: environment.theme.spacing.item) {
                ColorChip(color: color).frame(width: environment.theme.colorEditor.swatchSize, height: environment.theme.colorEditor.swatchSize).accessibilityHidden(true)
                Button(LocalizedStringResource("Use This Color", bundle: .module)) { draft.wrappedValue[edited.wrappedValue, in: appearance] = color }
            }
        } label: {
            Text("Drawn As", bundle: .module)
            Text(appearance.title)
            adjustment.solution.isMet ? nil : Text("No shade of this color is readable here.", bundle: .module)
        }
    }
}

private enum EditedColor: Hashable {
    case role(SolvedColorScheme.Role)
    case token(ColorToken)

    var title: Text {
        switch self {
        case .role(let role): Text(role.title)
        case .token(let token): token.title.map { title in Text(title) } ?? Text(verbatim: token.name)
        }
    }

    func drawn(from palette: ResolvedPalette, in environment: EnvironmentValues) -> DrawnColor {
        switch self {
        case .role(let role):
            let fill = SolvedColorScheme.Role.fills.first { fill in fill.label == role }.map { fill in palette[fill.rest].composited(over: palette.visibleCanvas) }
            return DrawnColor(color: palette[role], adjustment: palette.adjustments[role], ground: fill ?? palette.visibleCanvas, requirement: palette.requirements[role])
        case .token(let token):
            let drawn = palette.drawn(token, in: environment)
            return DrawnColor(color: drawn.color, adjustment: drawn.adjustment.flatMap { $0.isVisible ? $0 : nil }, ground: drawn.ground, requirement: palette.requirement(of: token))
        }
    }
}

private struct DrawnColor {
    let color: PerceptualColor
    let adjustment: ResolvedPalette.Adjustment?
    let ground: PerceptualColor
    let requirement: Contrast?

    var options: ColorOptions { ColorOptions(backdrop: requirement == nil ? nil : ground, contrast: requirement ?? .text) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Optional where Wrapped == Typography.Scale {
    fileprivate var factor: Double? {
        get { self?.rawValue }
        set { self = newValue.flatMap(Typography.Scale.init(rawValue:)) }
    }
}

extension EnvironmentValues {
    fileprivate mutating func show(_ traits: (scheme: ColorScheme, contrast: ColorSchemeContrast), reducesTransparency: Bool) {
        var appearance = resolvedAppearance
        (appearance.colorScheme, appearance.contrast, appearance.reduceTransparency) = (traits.scheme, traits.contrast, reducesTransparency)
        appearance.apply(to: &self)
    }
}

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
