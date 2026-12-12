internal import Color
internal import Encoding
internal import Foundation
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ThemeEditor<Preview: View>: View {
    @Environment(\.theme) private var inherited
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.colorSchemeContrast) private var systemContrast

    @State private var layer: ThemeDocument.Appearance = .all
    @State private var role: Palette.Role = .accent
    @State private var saveRequest: UUID?
    @State private var saveError: DomainError<ThemeReason>?

    private let session: ThemeEditorSession
    private let preview: Preview

    public init(_ session: ThemeEditorSession, @ViewBuilder preview: () -> Preview) {
        self.session = session
        self.preview = preview()
    }

    public init(_ session: ThemeEditorSession) where Preview == ThemePreview { self.init(session) { ThemePreview() } }

    public var body: some View {
        let (scheme, contrast) = appearance
        HSplitView {
            editor
            preview.themeDocument(session).environment(\.colorScheme, scheme).environment(\._colorSchemeContrast, contrast)
        }.safeAreaInset(edge: .bottom) {
            HStack {
                (saveError ?? session.validationError).map { error in Text(error.localizedDescription).foregroundStyle(.secondary) }
                Spacer()
                Button("Undo", systemImage: "arrow.uturn.backward", action: session.undoManager.undo).disabled(!session.undoManager.canUndo)
                Button("Redo", systemImage: "arrow.uturn.forward", action: session.undoManager.redo).disabled(!session.undoManager.canRedo)
                Button("Revert Changes", action: session.discardChanges).disabled(!session.hasChanges || session.isSaving)
                Button("Save") { saveRequest = UUID() }.keyboardShortcut(.defaultAction).disabled(session.isSaving || saveRequest != nil)
            }.padding().background(.bar)
        }.task(id: saveRequest) {
            switch saveRequest {
            case nil: break
            case .some:
                defer { saveRequest = nil }
                switch await Result(catching: { () async throws(DomainError<ThemeReason>) in try await session.save() }) {
                case .success: saveError = nil
                case .failure(let error): saveError = error
                }
            }
        }
    }

    private var editor: some View {
        Form {
            TextField("Name", text: Binding(get: { session.draft.name }, set: { name in session.edit { document in document.name = name } }))
            Section("Colors") {
                Picker("Appearance", selection: $layer) { ForEach([.all] + ThemeDocument.Appearance.resolvedCases, id: \.self) { appearance in Text(appearance.title).tag(appearance) } }
                Picker("Role", selection: $role) { ForEach(Palette.Role.allCases, id: \.self) { role in Text(role.title).tag(role) } }
                ColorPicker("Color", selection: Binding(get: color, set: updateColor))
                Button("Reset Color") { session.edit { document in document.colors[layer]?[role] = nil } }.disabled(session.draft.colors[layer]?[role] == nil)
            }
            Section("Layout") {
                Picker("Density", selection: Binding(get: { session.draft.metrics?.density }, set: updateDensity)) {
                    Text("Inherit").tag(nil as Density?)
                    ForEach(Density.allCases, id: \.self) { density in Text(density.title).tag(Optional(density)) }
                }
            }
        }.formStyle(.grouped)
    }

    private var appearance: (ColorScheme, ColorSchemeContrast) {
        switch layer {
        case .all: (systemScheme, systemContrast)
        case .light: (.light, .standard)
        case .dark: (.dark, .standard)
        case .lightIncreasedContrast: (.light, .increased)
        case .darkIncreasedContrast: (.dark, .increased)
        }
    }

    private func color() -> SwiftUI.Color {
        let (scheme, contrast) = appearance
        let theme = session.preview?.applying(to: inherited) ?? inherited
        return (session.draft.colors[layer]?[role] ?? theme.colors.unresolved(role).color(for: scheme, contrast: contrast)).swiftUIColor
    }

    private func updateColor(_ color: SwiftUI.Color) {
        let (scheme, contrast) = appearance
        let resolved = color.resolveHDR(in: AdaptiveColor.environment(for: scheme, contrast: contrast))
        session.edit { document in document.colors[layer, default: [:]][role] = PerceptualColor(resolved: resolved) }
    }

    private func updateDensity(_ density: Density?) {
        session.edit { document in
            let existing = document.metrics
            let updated = MetricsOverride(density: density, itemSpacing: existing?.itemSpacing, contentPadding: existing?.contentPadding, cornerRadius: existing?.cornerRadius)
            document.metrics = updated == MetricsOverride() ? nil : updated
        }
    }
}

public struct ThemePreview: View {
    @Environment(\.theme) private var theme

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            Text("Theme Preview").font(theme.typography.title)
            Text("Secondary text").font(theme.typography.body).foregroundStyle(theme.colors.secondary)
            Text("Selected").padding(theme.spacing.item).surface(.selection(strength: .selected), in: theme.surfaceShape)
            HStack(spacing: theme.spacing.item) {
                ForEach([Palette.Role.accent, .success, .warning, .destructive, .info], id: \.self) { role in
                    Circle().fill(theme.colors[role]).frame(width: theme.spacing.xl, height: theme.spacing.xl).accessibilityLabel(Text(role.title))
                }
            }
        }.foregroundStyle(theme.colors.primary).padding(theme.spacing.contentPadding).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(theme.colors.canvas)
    }
}

extension ThemeDocument.Appearance {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .all: "All Appearances"
        case .light: "Light"
        case .dark: "Dark"
        case .lightIncreasedContrast: "Light with Increased Contrast"
        case .darkIncreasedContrast: "Dark with Increased Contrast"
        }
    }
}

extension Density {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .compact: "Compact"
        case .regular: "Regular"
        case .comfortable: "Comfortable"
        }
    }
}

extension Palette.Role {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .canvas: "Canvas"
        case .surface: "Surface"
        case .panel: "Panel"
        case .raisedSurface: "Raised Surface"
        case .overlay: "Overlay"
        case .primary: "Primary Text"
        case .secondary: "Secondary Text"
        case .muted: "Muted Text"
        case .disabled: "Disabled Text"
        case .border: "Border"
        case .borderSubtle: "Subtle Border"
        case .accent: "Accent"
        case .selection: "Selection"
        case .success: "Success"
        case .warning: "Warning"
        case .destructive: "Destructive"
        case .info: "Information"
        case .scrim: "Scrim"
        case .shadow: "Shadow"
        }
    }
}
