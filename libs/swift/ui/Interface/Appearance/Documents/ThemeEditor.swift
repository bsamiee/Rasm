internal import Accessibility
internal import Algorithms
private import CasePathsCore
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

    private var appearance: (scheme: ColorScheme, contrast: ColorSchemeContrast) { layer.descriptor.traits ?? (systemScheme, systemContrast) }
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
            draft.seeds[dynamicMember: \.[seed]][default: session.preview?.document.seeds[seed] ?? SolvedColorScheme.default.configuration.seeds[keyPath: seed.descriptor.path]]
        }
        return Section {
            InheritedPicker(LocalizedStringResource.scheme, selection: draft.variant, inherited: variant, values: SolvedColorScheme.Variant.allCases) { Text($0.title) }
            ForEach(ThemeDocument.Seed.allCases, id: \.self) { seed in
                ColorField(seed.descriptor.title, color: color(seed), options: ColorOptions(supportsOpacity: false)).editCommit(.atEnd).undoable(nil)
            }
            ForEach((session.checkedPreview?.solvedPalette?.standardScheme.statusFindings ?? []).compactMap(StatusFinding.init), id: \.finding) { $0 }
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
            InheritedPicker(LocalizedStringResource.density, selection: metrics.density, inherited: density, values: Density.allCases) { Text($0.descriptor.title) }
            number(LocalizedStringResource.itemSpacing, selection: metrics.itemSpacing, inherited: base.spacing.item)
            number(LocalizedStringResource.contentPadding, selection: metrics.contentPadding, inherited: base.spacing.contentPadding)
            ForEach(CornerRadii.Tier.allCases, id: \.self) { tier in number(tier.descriptor.title, selection: metrics.radii[dynamicMember: \.[tier]], inherited: base.radii[tier]) }
        } header: {
            Text(.layout)
        }
    }

    private func typography(_ typography: Typography, following followed: Typography) -> some View {
        let own = draft.typography[omitting: Typography()]
        let range = Typography.Scale.range
        return Section {
            number(LocalizedStringResource.typeScale, selection: own.scale.rawValue, inherited: followed.scale?.rawValue ?? 1, range: range).help(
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
        _ title: LocalizedStringResource, selection: Binding<Value?>, inherited value: Value, range: ClosedRange<Double> = 0 ... .infinity
    ) -> some View {
        let baseline = Double(value)
        let input = Binding<Double?>(get: { selection.wrappedValue.map { Double($0) } }, set: { selection.wrappedValue = $0.map { Value($0) } })
        let reset = Text("Reset \(Text(title))", bundle: .module)
        return LabeledContent(title) {
            HStack {
                NumberField(title, value: input, scale: NumericScale(in: range, neutral: baseline), prompt: Text(baseline, format: .number)).labelsHidden().editCommit(.atEnd).undoable(nil)
                IconButton(reset, icon: .artwork(.symbol(inherited.symbols.undo))) { selection.wrappedValue = nil }.disabled(selection.wrappedValue == nil)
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
            Picker(LocalizedStringResource.textRole, selection: $fontRole) { ForEach(Typography.Role.allCases, id: \.self) { Text($0.descriptor.title).tag($0) } }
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
            FlowLayout(spacing: theme.spacing.item) { ForEach(roles, id: \.self) { role in Badge(Text(role.title), tone: role, showsStatusDot: true) } }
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
                Badge(Text(.selected), tone: .accent, isSelected: true)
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
                Button(LocalizedStringResource.undo, systemImage: theme.symbols.undo.name) { undoManager?.undo() }.disabled(undoManager?.canUndo != true)
                Button(LocalizedStringResource.redo, systemImage: theme.symbols.redo.name) { undoManager?.redo() }.disabled(undoManager?.canRedo != true)
                Button(LocalizedStringResource.revertChanges) { session.discardChanges(undoManager: undoManager) }.disabled(!session.hasChanges || session.isSaving)
                AsyncActionButton(LocalizedStringResource.save) { () async throws(InterfaceError) in _ = try await session.save() }.keyboardShortcut(.defaultAction).disabled(session.isSaving)
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }.padding(theme.spacing.contentPadding).onChange(of: session.validationError?.reason, initial: true) {
            session.validationError.map { AccessibilityNotification.Announcement($0.localizedDescription) }?.post()
        }
    }
}

private struct StatusFinding: View {
    @Environment(\.theme.symbols) private var symbols
    let finding: SolvedColorScheme.Finding
    let role: SolvedColorScheme.Role
    let other: SolvedColorScheme.Role
    let measured: Double
    let minimum: Double

    init?(_ finding: SolvedColorScheme.Finding) {
        switch (finding.target, finding.shortfall) {
        case (.role(let role), .distinction(let other, let measured, let minimum)): (self.finding, self.role, self.other, self.measured, self.minimum) = (finding, role, other, measured, minimum)
        case (.categorical, _), (.sequential, _), (.diverging, _), (.role, .contrast), (.role, .gamut): return nil
        }
    }

    var body: some View {
        LabeledContent {
            Text("\(Text(measured, format: .number.precision(.fractionLength(2)))) of \(Text(minimum, format: .number.precision(.fractionLength(2))))", bundle: .module).monospacedDigit()
        } label: {
            Label {
                Text("\(Text(role.title)) looks like \(Text(other.title))", bundle: .module)
            } icon: {
                symbols.warning.resolved.image
            }
            Text(finding.mode == .dark ? AppearanceChoice.dark.title : AppearanceChoice.light.title)
        }
    }
}

private struct ThemeColorSection: View {
    @Environment(\.theme.symbols) private var symbols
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
            layer.descriptor.traits.map { traits in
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
            Picker(LocalizedStringResource.appearance, selection: layer) { ForEach(ThemeDocument.Appearance.allCases, id: \.self) { appearance in Text(appearance.descriptor.title).tag(appearance) } }
            Toggle(LocalizedStringResource.reduceTransparency, isOn: transparency)
            Picker(LocalizedStringResource.role, selection: edited) {
                ForEach(choices, id: \.self) { choice in
                    let adjusted = shown.contains { $0.adjusted.contains(choice) }
                    Label {
                        choice.title
                    } icon: {
                        adjusted ? symbols.contrast.resolved.image : nil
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
            Text(appearance.descriptor.title)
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

extension ThemeDocument {
    fileprivate subscript(color: EditedColor, in appearance: Appearance) -> PerceptualColor? {
        get {
            switch color {
            case .role(let role): colors[appearance]?[role]
            case .token(let token): tokens[appearance]?[token.name]
            }
        }
        set {
            func set<Key: Hashable>(_ layers: inout [Appearance: [Key: PerceptualColor]], for key: Key) {
                var entries = layers[appearance] ?? [:]
                entries[key] = newValue
                layers[appearance] = entries.isEmpty ? nil : entries
            }
            switch color {
            case .role(let role): set(&colors, for: role)
            case .token(let token): set(&tokens, for: token.name)
            }
        }
    }
}
