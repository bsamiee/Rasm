public import Foundation
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func fileDropZoneOverlay(policy: FileDropPolicy = FileDropPolicy(), isEnabled: Bool = true, onDrop: @escaping @MainActor ([URL]) -> Bool) -> some View {
        modifier(FileDropOverlayModifier(policy: policy, isEnabled: isEnabled, onDrop: onDrop))
    }

    fileprivate func fileDropBorder(isTargeted: Bool, theme: Theme, idle: StrokeStyle? = nil) -> some View {
        overlay {
            (isTargeted ? StrokeStyle(lineWidth: 2) : idle).map { style in
                theme.radii.concentricShape(tier: .card).stroke(isTargeted ? theme.colors.accent : theme.colors.border, style: style).padding(style.lineWidth / 2)
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FileDropZone<Content: View>: View {
    private enum Prompt {
        case custom((Bool) -> Content)
        case standard(LocalizedStringResource, LocalizedStringResource?)
    }

    private let policy: FileDropPolicy
    private let interactivity: SurfaceInteractivity
    private let onDrop: @MainActor ([URL]) -> Bool
    private let prompt: Prompt

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var isTargeted = false
    @State private var isImporterPresented = false
    @FocusState private var isFocused: Bool

    public init(
        policy: FileDropPolicy = FileDropPolicy(), interactivity: SurfaceInteractivity = .interactive, onDrop: @escaping @MainActor ([URL]) -> Bool,
        @ContentBuilder content: @escaping (_ isTargeted: Bool) -> Content
    ) {
        self.policy = policy
        self.interactivity = interactivity
        self.onDrop = onDrop
        prompt = .custom(content)
    }

    private init(policy: FileDropPolicy, interactivity: SurfaceInteractivity, onDrop: @escaping @MainActor ([URL]) -> Bool, prompt: Prompt) {
        self.policy = policy
        self.interactivity = interactivity
        self.onDrop = onDrop
        self.prompt = prompt
    }

    public var body: some View {
        let content = Group {
            switch prompt {
            case .custom(let content): content(isTargeted)
            case .standard(let title, let subtitle): DefaultFileDropPrompt(title: title, subtitle: subtitle, isTargeted: isTargeted)
            }
        }.frame(maxWidth: .infinity).padding(theme.spacing.md)
        return Group {
            switch interactivity {
            case .automatic, .interactive:
                Button {
                    isImporterPresented = true
                } label: {
                    content.contentShape(Rectangle())
                }.buttonStyle(.plain).focused($isFocused).focusEffectDisabled().onKeyPress(.return) {
                    isImporterPresented = isEnabled
                    return isEnabled ? .handled : .ignored
                }
            case .passive: content
            }
        }.surface(isTargeted ? .selection(strength: .highlight) : .control(interactivity: interactivity), in: theme.radii.concentricShape(tier: .card)).fileDropBorder(
            isTargeted: isTargeted, theme: theme, idle: StrokeStyle(lineWidth: 1, dash: [5, 4])
        ).fileDropTarget(policy: policy, isTargeted: $isTargeted, onDrop: onDrop).focusVisibleRing(isFocused: isFocused, tier: .card).fileImporter(
            isPresented: $isImporterPresented, allowedContentTypes: policy.selectableTypes, allowsMultipleSelection: policy.allowsMultiple
        ) { result in _ = result.map { urls in policy.withAcceptedFiles(urls, url: \.self) { accepted in isEnabled && !accepted.isEmpty && onDrop(accepted) } } }.onChange(of: isEnabled) {
            _, enabled in isImporterPresented = enabled && isImporterPresented
        }.motionAnimation(.micro, value: isTargeted)
    }
}

extension FileDropZone where Content == Never {
    public init(
        _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, policy: FileDropPolicy = FileDropPolicy(), interactivity: SurfaceInteractivity = .interactive,
        onDrop: @escaping @MainActor ([URL]) -> Bool
    ) { self.init(policy: policy, interactivity: interactivity, onDrop: onDrop, prompt: .standard(title, subtitle)) }
}

private struct DefaultFileDropPrompt: View {
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource?
    let isTargeted: Bool

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: theme.spacing.xs) {
            Image(systemName: "tray.and.arrow.down").symbolVariant(isTargeted ? .fill : .none).font(theme.typography.title2).foregroundStyle(isTargeted ? theme.colors.accent : theme.colors.secondary)
                .accessibilityHidden(true)

            Text(title).font(theme.typography.headline).foregroundStyle(theme.colors.primary)

            subtitle.map { subtitle in Text(subtitle).font(theme.typography.caption).foregroundStyle(theme.colors.secondary) }
        }.multilineTextAlignment(.center).padding(.vertical, theme.spacing.sm)
    }
}

private struct FileDropOverlayModifier: ViewModifier {
    let policy: FileDropPolicy
    let isEnabled: Bool
    let onDrop: @MainActor ([URL]) -> Bool

    @Environment(\.theme) private var theme
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content.fileDropTarget(policy: policy, isEnabled: isEnabled, isTargeted: $isTargeted, onDrop: onDrop).fileDropBorder(isTargeted: isTargeted, theme: theme)
    }
}
