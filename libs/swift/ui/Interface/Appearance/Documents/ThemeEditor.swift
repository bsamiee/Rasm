internal import Algorithms
internal import CasePathsCore
internal import Color
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ThemeEditor<Preview: View>: View {
    @Environment(\.theme) private var inherited
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.undoManager) private var undoManager

    @State private var layer: ThemeDocument.Appearance = .all
    @State private var role: SolvedColorScheme.Role = .accent
    @State private var fontRole: Typography.Role = .body
    @State private var saveRequest: UUID?
    @State private var saveError: (draft: ThemeDocument, error: InterfaceError)?

    private let session: ThemeEditorSession
    private let preview: Preview

    public init(_ session: ThemeEditorSession, @ContentBuilder preview: () -> Preview) {
        self.session = session
        self.preview = preview()
    }

    public init(_ session: ThemeEditorSession) where Preview == ThemePreview { self.init(session) { ThemePreview() } }

    private var appearance: (ColorScheme, ColorSchemeContrast) { layer.traits ?? (systemScheme, systemContrast) }

    public var body: some View {
        let (scheme, contrast) = appearance
        let error = session.validationError ?? saveError.flatMap { $0.draft == session.draft ? $0.error : nil }
        return HSplitView {
            editor
            preview.themeDocument(session).environment(\.colorScheme, scheme).environment(\._colorSchemeContrast, contrast)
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

    private var editor: some View {
        let draft = Binding(get: { session.draft }, set: { updated in session.edit(undoManager: undoManager) { $0 = updated } })
        let theme = session.preview?.applying(to: inherited) ?? inherited
        let metrics = overrides(draft.metrics, empty: MetricsOverride())
        let typography = overrides(draft.typography, empty: Typography())
        let parentNames = Dictionary(uniqueKeysWithValues: session.parentThemes.map { ($0.id, $0.name) })
        let parents = session.parentThemes.map(\.id)
        let retainedParent = session.draft.parent.flatMap { parent in parentNames[parent] == nil ? parent : nil }
        let seed = { (seed: ThemeDocument.Seed) in
            Binding<PerceptualColor>(
                get: { session.draft.seeds[seed] ?? session.preview?.document.seeds[seed] ?? SolvedColorScheme.default.configuration.seeds[keyPath: seed.path] },
                set: { draft.seeds.wrappedValue[seed] = $0 })
        }
        let color = Binding<PerceptualColor>(
            get: {
                let (scheme, contrast) = appearance
                return session.draft.colors[layer]?[role] ?? theme.colors.unresolved(role).color(for: scheme, contrast: contrast)
            }, set: { draft.colors.wrappedValue[layer, default: [:]][role] = $0 })
        return Form {
            Section {
                TextField(LocalizedStringResource("Name", bundle: .module), text: draft.name)
                inheritedPicker(LocalizedStringResource("Parent Theme", bundle: .module), selection: draft.parent, values: parents + [retainedParent].compactMap(\.self)) { id in
                    Text(verbatim: parentNames[id] ?? id.uuidString)
                }
            } header: {
                Text("Theme", bundle: .module)
            }
            Section {
                inheritedPicker(LocalizedStringResource("Scheme", bundle: .module), selection: draft.variant, values: SolvedColorScheme.Variant.allCases) { Text($0.title) }
                ForEach(ThemeDocument.Seed.allCases, id: \.self) { field in colorPicker(field.title, selection: seed(field)) }
                Button(LocalizedStringResource("Reset Palette Seeds", bundle: .module)) { draft.seeds.wrappedValue = [:] }.disabled(session.draft.seeds.isEmpty)
            } header: {
                Text("Palette", bundle: .module)
            }
            Section {
                Picker(LocalizedStringResource("Appearance", bundle: .module), selection: $layer) {
                    ForEach([.all] + ThemeDocument.Appearance.resolvedCases, id: \.self) { appearance in Text(appearance.title).tag(appearance) }
                }
                Picker(LocalizedStringResource("Role", bundle: .module), selection: $role) { ForEach(SolvedColorScheme.Role.allCases, id: \.self) { role in Text(role.title).tag(role) } }
                colorPicker(LocalizedStringResource("Color", bundle: .module), selection: color)
                Button(LocalizedStringResource("Reset Color", bundle: .module)) {
                    let layerColors = (session.draft.colors[layer] ?? [:]).filter { entry in entry.key != role }
                    draft.colors.wrappedValue[layer] = layerColors.isEmpty ? nil : layerColors
                }.disabled(session.draft.colors[layer]?[role] == nil)
            } header: {
                Text("Colors", bundle: .module)
            }
            Section {
                inheritedPicker(LocalizedStringResource("Density", bundle: .module), selection: metrics.density, values: Density.allCases) { Text($0.title) }
                ForEach(Self.metricFields, id: \.1) { title, field, resolved in
                    number(title, selection: metrics[dynamicMember: field], inherited: Double(theme[keyPath: resolved]), number: { Double($0) }, value: { $0 < 0 ? nil : CGFloat($0) })
                }
            } header: {
                Text("Layout", bundle: .module)
            }
            Section {
                let range = Typography.Scale.range
                number(
                    LocalizedStringResource("Type Scale", bundle: .module), selection: typography.scale, inherited: theme.typography.scale?.rawValue ?? 1, number: \.rawValue,
                    value: Typography.Scale.init(rawValue:)
                ).help(Text("Allowed scale is \(range.lowerBound, format: .number) to \(range.upperBound, format: .number)", bundle: .module))
                fontPicker(typography.faces, preview: theme.typography)
            } header: {
                Text("Typography", bundle: .module)
            }
        }.formStyle(.grouped)
    }

    private static var metricFields: [(LocalizedStringResource, WritableKeyPath<MetricsOverride, CGFloat?>, KeyPath<Theme, CGFloat>)] {
        [
            (LocalizedStringResource("Item Spacing", bundle: .module), \.itemSpacing, \.spacing.item),
            (LocalizedStringResource("Content Padding", bundle: .module), \.contentPadding, \.spacing.contentPadding),
            (LocalizedStringResource("Corner Radius", bundle: .module), \.cornerRadius, \.radii.panel)
        ]
    }

    private func overrides<Value: Equatable & Sendable>(_ selection: Binding<Value?>, empty: Value) -> Binding<Value> {
        Binding(get: { selection.wrappedValue ?? empty }, set: { selection.wrappedValue = $0 == empty ? nil : $0 })
    }

    private func inheritedPicker<Value: Hashable>(_ title: LocalizedStringResource, selection: Binding<Value?>, values: [Value], label: @escaping (Value) -> Text) -> some View {
        Picker(title, selection: selection) {
            Text("Inherit", bundle: .module).tag(nil as Value?)
            ForEach(values, id: \.self) { label($0).tag(Optional($0)) }
        }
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

    private func fontPicker(_ faces: Binding<[Typography.Role: Typography.Face]>, preview: Typography) -> some View {
        let role = fontRole
        let selection = Binding(get: { faces.wrappedValue[role] }, set: { faces.wrappedValue[role] = $0 })
        let storedName: String? =
            switch selection.wrappedValue {
            case .custom(let name): name
            default: nil
            }
        let installed = InstalledFonts.shared.names(for: role)
        let fonts = installed + [storedName].compacted().filter { name in !installed.contains(name) }
        return Group {
            Picker(LocalizedStringResource("Text Role", bundle: .module), selection: $fontRole) { ForEach(Typography.Role.allCases, id: \.self) { Text($0.title).tag($0) } }
            inheritedPicker(LocalizedStringResource("Font Face", bundle: .module), selection: selection, values: [.system] + fonts.map(Typography.Face.custom(postScriptName:))) { face in
                switch face {
                case .system: Text("System", bundle: .module)
                case .custom(let name): Text(verbatim: name)
                }
            }
            Text("The quick brown fox jumps over the lazy dog.", bundle: .module).font(preview.font(for: role))
        }
    }

    private func colorPicker(_ title: LocalizedStringResource, selection: Binding<PerceptualColor>) -> some View {
        let (scheme, contrast) = appearance
        let environment = ResolvedAppearance(colorScheme: scheme, contrast: contrast).environmentValues
        return ColorPicker(
            title, selection: Binding(get: { selection.wrappedValue.swiftUIColor }, set: { color in selection.wrappedValue = PerceptualColor(resolved: color.resolvedHDR(in: environment)) }))
    }
}

public struct ThemePreview: View {
    @Environment(\.theme) private var theme

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            Text("Theme Preview", bundle: .module).font(theme.typography.title)
            Text("Secondary text", bundle: .module).font(theme.typography.body).foregroundStyle(theme.colors.secondary)
            Text("Selected", bundle: .module).padding(theme.spacing.item).surface(.wash(.selected), in: theme.surfaceShape(.panel))
            HStack(spacing: theme.spacing.item) {
                ForEach([SolvedColorScheme.Role.accent, .success, .warning, .destructive, .info], id: \.self) { role in
                    Circle().fill(theme.colors[role]).frame(width: theme.spacing.xl, height: theme.spacing.xl).accessibilityLabel(Text(role.title))
                }
            }
        }.foregroundStyle(theme.colors.primary).padding(theme.spacing.contentPadding).surface(.opaque(.raisedSurface), in: theme.surfaceShape(.panel)).padding(theme.spacing.contentPadding).frame(
            maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading
        ).background(theme.colors.canvas)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
