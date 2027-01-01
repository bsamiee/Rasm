internal import Accessibility
internal import Algorithms
public import Color
internal import CoreText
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

    public init(_ session: ThemeEditorSession, tokens: [ColorToken] = [], @ContentBuilder preview: () -> Preview = { ThemePreview() }) {
        self.session = session
        self.tokens = Array(tokens.uniqued())
        self.preview = preview()
    }

    private var appearance: (scheme: ColorScheme, contrast: ColorSchemeContrast) { layer.traits ?? (systemScheme, systemContrast) }
    private var transparency: Binding<Bool> { $reducesTransparency[default: systemReducesTransparency] }
    private var draft: Binding<ThemeDocument> {
        Binding(get: { session.draft }, set: { updated in session.edit(LocalizedStringResource.theme.resolved(in: locale), undoManager: undoManager) { $0 = updated } })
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
            TextField(LocalizedStringResource.name, text: draft.name)
            InheritedPicker(LocalizedStringResource.parentTheme, selection: draft.parent, values: session.parentThemes.map(\.id) + [retained].compacted()) { id in
                Text(verbatim: names[id] ?? id.uuidString)
            }
        } header: {
            Text(.theme)
        }
    }

    private func palette(following followed: Theme) -> some View {
        let isSolvedAnew = session.parent?.document.variant == nil && !session.draft.seeds.isEmpty
        let variant: SolvedColorScheme.Variant = isSolvedAnew ? .fidelity : followed.colors.standardScheme.configuration.variant
        let color = { (seed: ThemeDocument.Seed) in
            draft.seeds[dynamicMember: \.[seed]][default: session.preview?.document.seeds[seed] ?? SolvedColorScheme.default.configuration.seeds[keyPath: seed.path]]
        }
        return Section {
            InheritedPicker(LocalizedStringResource.scheme, selection: draft.variant, inherited: variant, values: SolvedColorScheme.Variant.allCases) { Text($0.title) }
            ForEach(ThemeDocument.Seed.allCases, id: \.self) { seed in ColorField(seed.title, color: color(seed), options: ColorOptions(supportsOpacity: false)).editCommit(.atEnd).undoable(nil) }
            ForEach(session.checkedPreview?.solvedPalette?.standardScheme.statusFindings ?? [], id: \.self, content: StatusFinding.init)
            Button(LocalizedStringResource.resetPaletteSeeds) { draft.seeds.wrappedValue = [:] }.disabled(session.draft.seeds.isEmpty)
        } header: {
            Text(.palette)
        }
    }

    private func layout(following followed: Theme) -> some View {
        let metrics = draft.metrics[omitting: MetricsOverride()]
        let density = session.parent?.document.metrics?.density ?? Density.allCases.first { density in density.metrics == (followed.spacing, followed.radii) }
        var base = inherited
        base.apply(MetricsOverride(density: metrics.wrappedValue.density).merging(over: session.parent?.document.metrics))
        return Section {
            InheritedPicker(LocalizedStringResource.density, selection: metrics.density, inherited: density, values: Density.allCases) { Text($0.title) }
            number(LocalizedStringResource.itemSpacing, selection: metrics.itemSpacing, inherited: base.spacing.item)
            number(LocalizedStringResource.contentPadding, selection: metrics.contentPadding, inherited: base.spacing.contentPadding)
            ForEach(CornerRadii.Tier.allCases, id: \.self) { tier in number(tier.title, selection: metrics.radii[dynamicMember: \.[tier]], inherited: base.radii[tier]) }
        } header: {
            Text(.layout)
        }
    }

    private func typography(_ typography: Typography, following followed: Typography) -> some View {
        let own = draft.typography[omitting: Typography()]
        let range = Typography.Scale.range
        return Section {
            number(LocalizedStringResource.typeScale, selection: own.scale.factor, inherited: followed.scale?.rawValue ?? 1, range: range).help(
                Text("Allowed scale is \(range.lowerBound, format: .number) to \(range.upperBound, format: .number)", bundle: .module))
            number(LocalizedStringResource.stackedLayoutScale, selection: own.ownStackingScale, inherited: followed.stackingScale)
            number(LocalizedStringResource.largeControlScale, selection: own.ownLargeControlScale, inherited: followed.largeControlScale)
            number(LocalizedStringResource.minimumPointSize, selection: own.ownMinimumPointSize, inherited: followed.minimumPointSize)
            styleFields(own.styles, preview: typography, following: followed)
        } header: {
            Text(.typography)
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
                IconButton(reset, icon: .system("arrow.uturn.backward")) { selection.wrappedValue = nil }.disabled(selection.wrappedValue == nil)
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
            Picker(LocalizedStringResource.textRole, selection: $fontRole) { ForEach(Typography.Role.allCases, id: \.self) { Text($0.title).tag($0) } }
            InheritedPicker(LocalizedStringResource.fontFace, selection: style.face, inherited: followed.styles[role]?.face ?? .system, values: faces) { face in
                switch face {
                case .system: Text(.system)
                case .custom(let name): Text(verbatim: name)
                }
            }
            InheritedPicker(LocalizedStringResource.weight, selection: style.weight, inherited: followed.styles[role]?.weight, values: Typography.Weight.allCases) { weight in
                Text(weight.rawValue, format: .number).fontWeight(weight.fontWeight)
            }
            number(LocalizedStringResource.tracking, selection: style.tracking, inherited: followed.styles[role]?.tracking ?? 0, range: -.infinity ... .infinity)
            InheritedPicker(LocalizedStringResource.lineHeight, selection: style.lineHeight, inherited: followed.styles[role]?.lineHeight, values: heights) { Text($0.title) }
            Text("The quick brown fox jumps over the lazy dog.", bundle: .module).textRole(role).environment(\.configuredTheme.typography, preview)
        }
    }
}

public struct ThemePreview: View {
    @Environment(\.theme) private var theme

    @State private var text = ""

    private let roles: [SolvedColorScheme.Role]
    private let elevations: [Elevation.Level]

    public init(roles: [SolvedColorScheme.Role] = [.accent, .success, .warning, .destructive, .info], elevations: [Elevation.Level] = Elevation.Level.allCases) {
        self.roles = Array(roles.uniqued())
        self.elevations = Array(elevations.uniqued())
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.section) {
            card
            FlowLayout(spacing: theme.spacing.item) { ForEach(roles, id: \.self) { role in Badge(role.title, tone: role, showsStatusDot: true) } }
            FlowLayout(spacing: theme.spacing.section) {
                ForEach(elevations, id: \.self) { level in
                    SwiftUI.Color.clear.frame(width: theme.spacing.xxl, height: theme.spacing.xxl).surface(.opaque(.panel), in: theme.surfaceShape(.card), elevation: level)
                }
            }.accessibilityHidden(true)
        }.foregroundStyle(theme.colors.primary).padding(theme.spacing.section).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(theme.colors.canvas)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            HStack(spacing: theme.spacing.item) {
                VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                    Text(.themePreview).textRole(.headline)
                    Text("Secondary text", bundle: .module).textRole(.callout).foregroundStyle(theme.colors.secondary)
                }
                Spacer()
                Badge(LocalizedStringResource.selected, tone: .accent, isSelected: true)
            }
            TextField(LocalizedStringResource.field, text: $text).textFieldStyle(.framed)
            FlowLayout(spacing: theme.spacing.item) {
                Button(LocalizedStringResource.continue) {}.actionPresentation(ActionPresentation(prominence: .prominent))
                Button(LocalizedStringResource.cancel) {}
                Button(LocalizedStringResource.delete, role: .destructive) {}
                Button(LocalizedStringResource.disabled) {}.disabled(true)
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
                Button(LocalizedStringResource.undo, systemImage: "arrow.uturn.backward") { undoManager?.undo() }.disabled(undoManager?.canUndo != true)
                Button(LocalizedStringResource.redo, systemImage: "arrow.uturn.forward") { undoManager?.redo() }.disabled(undoManager?.canRedo != true)
                Button(LocalizedStringResource.revertChanges) { session.discardChanges(undoManager: undoManager) }.disabled(!session.hasChanges || session.isSaving)
                AsyncActionButton(LocalizedStringResource.save) { () async throws(InterfaceError) in _ = try await session.save() }.keyboardShortcut(.defaultAction).disabled(session.isSaving)
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }.padding(theme.spacing.contentPadding).onChange(of: session.validationError?.reason, initial: true) {
            session.validationError.map { AccessibilityNotification.Announcement($0.localizedDescription).post() }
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
        let named = tokens.map(EditedColor.token)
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
            Picker(LocalizedStringResource.appearance, selection: layer) { ForEach(ThemeDocument.Appearance.allCases, id: \.self) { appearance in Text(appearance.title).tag(appearance) } }
            Toggle(LocalizedStringResource.reduceTransparency, isOn: transparency)
            Picker(LocalizedStringResource.role, selection: edited) {
                ForEach(choices, id: \.self) { choice in
                    let adjusted = shown.contains { $0.adjusted.contains(choice) }
                    Label {
                        choice.title
                    } icon: {
                        adjusted ? Image(systemName: "circle.lefthalf.filled") : nil
                    }.accessibilityValue(Text(.adjustedForContrast), isEnabled: adjusted).tag(choice)
                }
            }
            selected.map { selected in
                ColorField(
                    LocalizedStringResource.color, color: draft[dynamicMember: \.[choice, in: layer.wrappedValue]][default: selected.adjustment?.authored ?? selected.color], options: selected.options
                ).editCommit(.atEnd).undoable(nil)
            }
            ForEach(shown, id: \.appearance) { result in result.selected.adjustment.map { adjustment in correction(adjustment, in: result.appearance) } }
            Button(LocalizedStringResource.resetColor) { draft.wrappedValue[choice, in: layer.wrappedValue] = nil }.disabled(draft.wrappedValue[choice, in: layer.wrappedValue] == nil)
        } header: {
            Text(.colors)
        }
    }

    private func correction(_ adjustment: ResolvedPalette.Adjustment, in appearance: ThemeDocument.Appearance) -> some View {
        let color = adjustment.solution.color
        return LabeledContent {
            HStack(spacing: environment.theme.spacing.item) {
                ColorChip(color: color).accessibilityHidden(true)
                Button(LocalizedStringResource.useThisColor) { draft.wrappedValue[edited.wrappedValue, in: appearance] = color }
            }
        } label: {
            Text(.drawnAs)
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
        switch self {
        case .variable: .variable
        case .tight: .tight
        case .normal: .normal
        case .loose: .loose
        default: .custom
        }
    }
}

extension CornerRadii.Tier {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .control: .controlCorners
        case .card: .cardCorners
        case .panel: .panelCorners
        case .sheet: .sheetCorners
        case .pill: .pillCorners
        }
    }
}

extension Density {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .compact: .compact
        case .regular: .regular
        case .comfortable: .comfortable
        }
    }
}

extension SolvedColorScheme.Role {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .canvas: .canvas
        case .surface: .surface
        case .panel: .panel
        case .overlay: .overlay
        case .raisedSurface: .raisedSurface
        case .disabledSurface: .disabledSurface
        case .hover: .hover
        case .pressed: .pressed
        case .highlight: .highlight
        case .selected: .selected
        case .destructiveSurface: .destructiveSurface
        case .primary: .primaryText
        case .secondary: LocalizedStringResource("Secondary Text", bundle: .module)
        case .muted: .mutedText
        case .accent: .accent
        case .success: .success
        case .warning: .warning
        case .destructive: .destructive
        case .info: .information
        case .disabled: .disabledText
        case .controlBorder: .controlBorder
        case .borderFocused: .focusedBorder
        case .borderAccent: .accentBorder
        case .borderDestructive: .destructiveBorder
        case .primaryForeground: .textOnPrimary
        case .primaryHover: .primaryHovered
        case .primaryPressed: .primaryPressed
        case .accentForeground: .textOnAccent
        case .accentHover: .accentHovered
        case .accentPressed: .accentPressed
        case .destructiveForeground: .textOnDestructive
        case .destructiveHover: .destructiveHovered
        case .destructivePressed: .destructivePressed
        case .borderSubtle: .subtleBorder
        case .border: .border
        case .scrim: .scrim
        case .shadow: .shadow
        }
    }
}

extension SolvedColorScheme.Variant {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .fidelity: .fidelity
        case .tonal: .tonal
        case .vibrant: .vibrant
        case .monochrome: .monochrome
        }
    }
}

extension ThemeDocument.Appearance {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .all: .allAppearances
        case .light: .light
        case .dark: .dark
        case .lightIncreasedContrast: .lightWithIncreasedContrast
        case .darkIncreasedContrast: .darkWithIncreasedContrast
        }
    }
}

extension ThemeDocument.Seed {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .light: .lightSeed
        case .dark: .darkSeed
        case .accent: .accentSeed
        case .success: .successSeed
        case .warning: .warningSeed
        case .destructive: .destructiveSeed
        case .info: .informationSeed
        }
    }
}

extension Typography.Role {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .largeTitle: .largeTitle
        case .title: .title
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .body: .body
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption
        case .caption2: .caption2
        case .reading: .reading
        case .code: .code
        }
    }
}
