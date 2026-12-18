internal import AppKit
internal import Color
internal import Foundation
internal import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

struct OverlayEntryHostView: View {
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.renderActivity) private var renderActivity
    @State private var isHovered = false

    let entry: OverlayEntry
    weak var controller: OverlayController?
    let generation: UUID

    var body: some View {
        let isVisible = windowObserver.map { observer in observer.isVisible && !observer.isOccluded } ?? false
        let interactive = isVisible && entry.interaction.acceptsInput && entry.context.phase.isLive
        let canDismiss = interactive && entry.allowsInteractiveDismissal
        let exposure: OverlayPanelExposure = isVisible ? .visible(acceptsInput: entry.interaction.acceptsInput, activity: renderActivity) : .hidden
        entry.renderedContent.modifier(OverlayEscapeCue(context: entry.context)).environment(\.overlayContext, entry.context).modifier(
            OverlayGestureModifier(gesture: entry.gesture, isEnabled: canDismiss) { entry.context.dismiss(reason: .gesture) }
        ).frame(maxWidth: entry.layout.maxWidth, maxHeight: entry.layout.maxHeight).disabled(entry.interaction.acceptsInput && !entry.context.phase.isLive).accessibilityHidden(!isVisible)
            .accessibilityAction(.escape) { controller?.handlePanelEscape(id: entry.id) }.observeWindow(onEvent: { event, _ in
                switch event {
                case .resignedKey: entry.context.disarmEscape()
                default: break
                }
            }).onChange(of: exposure, initial: true) { _, next in controller?.panelExposure(next, for: entry.id, generation: generation) }.onHoverIntent { isHovered = $0 }.suppressesPointerHover(
                !interactive
            ).onChange(of: interactive && isHovered) { _, hovering in controller?.panelHover(hovering, over: entry, generation: generation) }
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
            content.onRoutedWheel { delivery in
                switch delivery {
                case .packet(let packet, _, _, let onset) where isEnabled:
                    let sample = WheelSample(packet, axis: dismiss.axis, startsSequence: onset != nil)
                    switch dismiss.step(for: sample, sequence: wheel, accumulated: wheel.pendingPosition ?? 0) {
                    case .tracking(let next, _, let consumed):
                        wheel = next
                        return consumed
                    case .dismiss:
                        wheel = .idle
                        onDismiss()
                        return true
                    case nil: return false
                    }
                case .interrupted, .packet:
                    wheel = .idle
                    return false
                }
            }.onChange(of: isEnabled) { wheel = .idle }.onDisappear { wheel = .idle }
        case nil: content
        }
    }
}

struct OverlayEscapeCue: ViewModifier {
    @Environment(\.theme) private var theme
    let context: OverlayPresentationContext

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            Text("Press Escape again to dismiss", bundle: .module).font(theme.typography.caption).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(
                .panel, in: Capsule()
            ).padding(.bottom, theme.spacing.sm).opacity(context.isEscapeArmed ? 1 : 0).allowsHitTesting(false).accessibilityHidden(true)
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
        }.padding(theme.spacing.lg).frame(minWidth: width.lowerBound, maxWidth: width.upperBound).surface(.panel, in: theme.surfaceShape(.panel))
    }
}

private struct DialogCancel: View {
    @Environment(\.overlayContext) private var context

    let title: LocalizedStringResource
    var allowsCancelShortcut = true
    let action: @MainActor () -> Void

    var body: some View {
        Button(title, role: .cancel, action: action).keyboardShortcut(!allowsCancelShortcut || context?.requiresTwoStageEscape == true || context?.hasCloseVeto == true ? nil : .cancelAction)
    }
}

struct ConfirmDialogCard: View {
    @Environment(\.theme) private var theme
    let configuration: OverlayConfirmConfiguration
    let handle: OverlayHandle<Bool>

    var body: some View {
        DialogCard(title: configuration.title, message: configuration.message, width: theme.panels.dialogWidthRange) {
            EmptyView()
        } actions: {
            DialogCancel(title: configuration.cancelLabel) { handle.complete(false) }
            Button(configuration.confirmLabel, role: configuration.isDestructive ? .destructive : nil) { handle.complete(true) }.keyboardShortcut(.defaultAction)
        }
    }
}

struct PromptDialogCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.overlayContext) private var overlayContext
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    let configuration: OverlayPromptConfiguration
    let handle: OverlayHandle<String>
    @State private var text: String
    @State private var isFocused = false
    @State private var isComposing = false

    init(configuration: OverlayPromptConfiguration, handle: OverlayHandle<String>) {
        self.configuration = configuration
        self.handle = handle
        _text = State(initialValue: configuration.initialText)
    }

    var body: some View {
        let font = theme.typography.body.resolve(in: fontContext).ctFont as NSFont
        let ink = NSColor(cgColor: theme.colors.resolved(for: colorScheme, contrast: contrast)[.primary].cgColor) ?? .labelColor
        DialogCard(title: configuration.title, message: configuration.message, width: theme.panels.promptWidthRange) {
            NativeSingleLineField(
                text: $text, accessibilityLabel: configuration.title.resolved(in: locale), font: font, textColor: ink, initiallyFocused: true, isFocused: $isFocused, isComposing: $isComposing,
                commands: NativeFieldCommands(
                    onSubmit: { _ in
                        handle.complete(text)
                        return true
                    },
                    onCancel: {
                        let defersEscape = overlayContext?.requiresTwoStageEscape == true || overlayContext?.hasCloseVeto == true
                        switch defersEscape {
                        case true: return false
                        case false:
                            handle.dismiss()
                            return true
                        }
                    })
            ).overlay(alignment: .leading) {
                (text.isEmpty && !isComposing ? configuration.placeholder.map { Text($0) } : nil).map { prompt in
                    prompt.font(theme.typography.body).foregroundStyle(theme.colors.secondary).allowsHitTesting(false).accessibilityHidden(true)
                }
            }.modifier(FieldChromeModifier(chrome: .inset, isFocused: isFocused))
        } actions: {
            DialogCancel(title: configuration.cancelLabel, allowsCancelShortcut: !isComposing, action: handle.dismiss)
            Button(configuration.submitLabel) { handle.complete(text) }.keyboardShortcut(isComposing ? nil : .defaultAction)
        }
    }
}

struct ChoiceDialogCard<Item: Identifiable & Sendable, Row: View>: View {
    @Environment(\.theme) private var theme
    let configuration: OverlayChoiceConfiguration<Item>
    let handle: OverlayHandle<Item>
    let row: @MainActor (Item) -> Row
    @FocusState private var focusedItem: Item.ID?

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
                        }.buttonStyle(.plain).focused($focusedItem, equals: item.id).focusEffectDisabled().focusVisibleRing(isFocused: focusedItem == item.id)
                    }
                }.padding(.horizontal, theme.spacing.sm)
            }.scrollBounceBehavior(.basedOnSize).scrollEdgeEffectStyle(.soft, for: .vertical).concentricScrollIndicators(edges: .bottom).frame(maxHeight: theme.panels.choiceMaxHeight)
        }.padding(.bottom, theme.spacing.sm).frame(minWidth: theme.panels.choiceMinWidth, maxWidth: theme.panels.choiceMaxWidth).surface(.panel, in: theme.surfaceShape(.panel))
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
        }.padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).surface(.panel, in: theme.surfaceShape(.pill)).accessibilityElement(children: .combine)
    }
}
