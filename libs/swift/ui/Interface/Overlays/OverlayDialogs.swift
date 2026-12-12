internal import Foundation
internal import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

struct OverlayEntryHostView: View {
    @Environment(\.windowState) private var windowState
    @Environment(\.renderActivity) private var renderActivity

    let entry: OverlayEntry
    weak var controller: OverlayController?
    let generation: UUID

    var body: some View {
        let interactive = entry.interaction.acceptsInput && entry.context.phase.isLive
        let canDismiss = interactive && entry.allowsInteractiveDismissal
        let exposure: OverlayPanelExposure = windowState.isVisible && !windowState.isOccluded ? .visible(acceptsInput: entry.interaction.acceptsInput, activity: renderActivity) : .hidden
        entry.renderedContent.modifier(OverlayEscapeCue(context: entry.context)).environment(\.overlayContext, entry.context).modifier(
            OverlayGestureModifier(gesture: entry.gesture, isEnabled: canDismiss) { entry.context.dismiss(reason: .gesture) }
        ).accessibilityAction(.escape) {
            switch canDismiss {
            case true: controller?.handlePanelEscape(id: entry.id)
            case false: break
            }
        }.onChange(of: windowState.isKey) { _, isKey in
            switch !isKey && entry.context.isEscapeArmed {
            case true: entry.context.disarmEscape()
            case false: break
            }
        }.onChange(of: exposure, initial: true) { _, next in controller?.panelExposure(next, for: entry.id, generation: generation) }.onHoverIntent { hovered in
            controller.map { owner in owner.mountID.map { mount in owner.hover(interactive && hovered, over: entry, mountID: mount) } }
        }
    }
}

struct OverlayGestureModifier: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    @State private var wheel = WheelSequence<CGFloat>.idle

    let gesture: OverlayGesture?
    let isEnabled: Bool
    let onDismiss: @MainActor () -> Void

    func body(content: Content) -> some View {
        switch gesture {
        case .dragDismiss(let drag):
            content.pointerDrag(drag.configuration, isEnabled: isEnabled) { transition in
                switch (transition.phase, transition.sample) {
                case (.ended, let sample?) where drag.shouldDismiss(for: sample.translation, layoutDirection: direction): onDismiss()
                default: break
                }
            }
        case .wheelDismiss(let dismiss):
            content.onWheelScroll { event, _ in
                let sample = isEnabled ? WheelSample(event, axis: dismiss.axis) : nil
                return sample.flatMap { dismiss.evaluating(sample: $0, sequence: wheel, accumulated: wheel.pendingPosition ?? 0) }.map { result in
                    wheel = result.sequence
                    switch result.shouldDismiss {
                    case true: onDismiss()
                    case false: break
                    }
                    return result.consumed
                } ?? false
            }.onChange(of: isEnabled) { _, enabled in
                switch enabled {
                case false: wheel = .idle
                case true: break
                }
            }.onDisappear { wheel = .idle }
        case nil: content
        }
    }
}

struct OverlayEscapeCue: ViewModifier {
    @Environment(\.theme) private var theme
    let context: OverlayPresentationContext

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            switch context.isEscapeArmed {
            case true:
                Text("Press Escape again to dismiss", bundle: .module).font(theme.typography.caption).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(
                    .panel, in: Capsule()
                ).padding(.bottom, theme.spacing.sm).allowsHitTesting(false).accessibilityHidden(true).transition(.opacity)
            case false: EmptyView()
            }
        }
    }
}

private struct DialogCard<BodyContent: View, Actions: View>: View {
    @Environment(\.theme) private var theme

    let title: LocalizedStringResource
    let message: LocalizedStringResource?
    let width: ClosedRange<CGFloat>
    @ContentBuilder let bodyContent: @MainActor () -> BodyContent
    @ContentBuilder let actions: @MainActor () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.md) {
            Text(title).font(theme.typography.headline).accessibilityAddTraits(.isHeader)
            switch message {
            case let copy?: Text(copy).font(theme.typography.body).foregroundStyle(.secondary)
            case nil: EmptyView()
            }
            bodyContent()
            HStack(spacing: theme.spacing.sm) {
                Spacer(minLength: 0)
                actions()
            }
        }.padding(theme.spacing.lg).frame(minWidth: width.lowerBound, maxWidth: width.upperBound).surface(.panel, in: theme.radii.concentricShape(tier: .panel))
    }
}

private struct DialogCancel: View {
    @Environment(\.overlayContext) private var context

    let title: LocalizedStringResource
    let action: @MainActor () -> Void

    var body: some View { Button(title, role: .cancel, action: action).keyboardShortcut(context?.requiresTwoStageEscape == true || context?.hasCloseVeto == true ? nil : .cancelAction) }
}

struct ConfirmDialogCard: View {
    let configuration: OverlayConfirmConfiguration
    let handle: OverlayHandle<Bool>

    var body: some View {
        DialogCard(title: configuration.title, message: configuration.message, width: 280...420) {
            EmptyView()
        } actions: {
            DialogCancel(title: configuration.cancelLabel) { handle.complete(false) }
            Button(configuration.confirmLabel, role: configuration.isDestructive ? .destructive : nil) { handle.complete(true) }.keyboardShortcut(.defaultAction)
        }
    }
}

struct PromptDialogCard: View {
    let configuration: OverlayPromptConfiguration
    let handle: OverlayHandle<String>
    @State private var text: String

    init(configuration: OverlayPromptConfiguration, handle: OverlayHandle<String>) {
        self.configuration = configuration
        self.handle = handle
        _text = State(initialValue: configuration.initialText)
    }

    var body: some View {
        DialogCard(title: configuration.title, message: configuration.message, width: 300...440) {
            TextField(text: $text, prompt: configuration.placeholder.map { Text($0) }) { Text(configuration.title) }.textFieldStyle(.bordered).textInputBorderShape(.roundedRectangle).onSubmit {
                handle.complete(text)
            }
        } actions: {
            DialogCancel(title: configuration.cancelLabel, action: handle.dismiss)
            Button(configuration.submitLabel) { handle.complete(text) }.keyboardShortcut(.defaultAction)
        }
    }
}

struct ChoiceDialogCard<Item: Identifiable & Sendable, Row: View>: View {
    @Environment(\.theme) private var theme
    let configuration: OverlayChoiceConfiguration<Item>
    let handle: OverlayHandle<Item>
    let row: @MainActor (Item) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Text(configuration.title).font(theme.typography.headline).accessibilityAddTraits(.isHeader).padding(.horizontal, theme.spacing.sm).padding(.top, theme.spacing.sm)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: theme.spacing.xs) {
                    ForEach(configuration.items) { item in
                        Button {
                            handle.complete(item)
                        } label: {
                            row(item).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, theme.spacing.sm)
            }.frame(maxHeight: 320)
        }.padding(.bottom, theme.spacing.sm).frame(minWidth: 280, maxWidth: 460).surface(.panel, in: theme.radii.concentricShape(tier: .panel))
    }
}

struct OverlayHUDCard: View {
    @Environment(\.theme) private var theme
    let configuration: OverlayHUDConfiguration

    var body: some View {
        HStack(spacing: theme.spacing.sm) {
            switch configuration.systemImage {
            case let systemImage?: Image(systemName: systemImage).imageScale(.large).accessibilityHidden(true)
            case nil: EmptyView()
            }
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                Text(configuration.title).font(theme.typography.headline)
                switch configuration.subtitle {
                case let subtitle?: Text(subtitle).font(theme.typography.subheadline).foregroundStyle(.secondary)
                case nil: EmptyView()
                }
            }
        }.padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).surface(.panel, in: theme.radii.concentricShape(tier: .pill)).accessibilityElement(children: .combine)
    }
}
