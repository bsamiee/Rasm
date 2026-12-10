internal import Appearance
internal import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

struct OverlayEntryHostView: View {
    let entry: OverlayEntry
    weak var controller: OverlayController?

    var body: some View {
        entry.renderedContent
            .environment(\.overlayContext, entry.context)
            .environment(controller)
    }
}

struct ConfirmDialogCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.overlayContext) private var context
    let configuration: OverlayConfirmConfiguration
    let handle: OverlayHandle<Bool>

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.md) {
            Text(configuration.title)
                .font(theme.typography.headline)
            if let message = configuration.message {
                Text(message)
                    .font(theme.typography.body)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: theme.spacing.sm) {
                Spacer(minLength: 0)
                Button(configuration.cancelLabel, role: .cancel) {
                    handle.complete(false)
                }
                .keyboardShortcut(context?.requiresTwoStageEscape == true || context?.hasCloseVeto == true ? nil : .cancelAction)
                Button(configuration.confirmLabel, role: configuration.isDestructive ? .destructive : nil) {
                    handle.complete(true)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(theme.spacing.lg)
        .frame(minWidth: 280, maxWidth: 420)
        .surface(.panel, in: theme.radii.concentricShape(tier: .panel))
    }
}

struct PromptDialogCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.overlayContext) private var context
    let configuration: OverlayPromptConfiguration
    let handle: OverlayHandle<String>
    @State private var text: String

    init(configuration: OverlayPromptConfiguration, handle: OverlayHandle<String>) {
        self.configuration = configuration
        self.handle = handle
        _text = State(initialValue: configuration.initialText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.md) {
            Text(configuration.title)
                .font(theme.typography.headline)
            if let message = configuration.message {
                Text(message)
                    .font(theme.typography.body)
                    .foregroundStyle(.secondary)
            }
            TextField(
                text: $text,
                prompt: configuration.placeholder.map { label in Text(label) },
            ) {
                Text(configuration.title)
            }
            .textFieldStyle(.bordered)
            .textInputBorderShape(.roundedRectangle)
            .onSubmit {
                handle.complete(text)
            }
            HStack(spacing: theme.spacing.sm) {
                Spacer(minLength: 0)
                Button(configuration.cancelLabel, role: .cancel) {
                    handle.dismiss()
                }
                .keyboardShortcut(context?.requiresTwoStageEscape == true || context?.hasCloseVeto == true ? nil : .cancelAction)
                Button(configuration.submitLabel) {
                    handle.complete(text)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(theme.spacing.lg)
        .frame(minWidth: 300, maxWidth: 440)
        .surface(.panel, in: theme.radii.concentricShape(tier: .panel))
    }
}

struct ChoiceDialogCard<Item: Identifiable & Sendable, Row: View>: View {
    @Environment(\.theme) private var theme
    let configuration: OverlayChoiceConfiguration<Item>
    let handle: OverlayHandle<Item>
    let row: @MainActor (Item) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Text(configuration.title)
                .font(theme.typography.headline)
                .padding(.horizontal, theme.spacing.sm)
                .padding(.top, theme.spacing.sm)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: theme.spacing.xs) {
                    ForEach(configuration.items) { item in
                        Button {
                            handle.complete(item)
                        } label: {
                            row(item)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, theme.spacing.sm)
            }
            .frame(maxHeight: 320)
        }
        .padding(.bottom, theme.spacing.sm)
        .frame(minWidth: 280, maxWidth: 460)
        .surface(.panel, in: theme.radii.concentricShape(tier: .panel))
    }
}

struct OverlayHUDCard: View {
    @Environment(\.theme) private var theme
    let configuration: OverlayHUDConfiguration

    var body: some View {
        HStack(spacing: theme.spacing.sm) {
            if let systemImage = configuration.systemImage {
                Image(systemName: systemImage)
                    .imageScale(.large)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                Text(configuration.title)
                    .font(theme.typography.headline)
                if let subtitle = configuration.subtitle {
                    Text(subtitle)
                        .font(theme.typography.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, theme.spacing.md)
        .padding(.vertical, theme.spacing.sm)
        .surface(.panel, in: theme.radii.concentricShape(tier: .pill))
    }
}
