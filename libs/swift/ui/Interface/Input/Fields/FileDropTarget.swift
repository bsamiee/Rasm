public import Appearance
public import Foundation
public import Interaction
internal import Motion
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
    private let policy: FileDropPolicy
    private let interactivity: SurfaceInteractivity
    private let onDrop: @MainActor ([URL]) -> Bool
    private let content: (Bool) -> Content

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
        self.content = content
    }

    public var body: some View {
        let prompt = content(isTargeted).frame(maxWidth: .infinity).padding(theme.spacing.md)

        Group {
            switch interactivity {
            case .automatic, .interactive:
                Button {
                    isImporterPresented = true
                } label: {
                    prompt.contentShape(Rectangle())
                }.buttonStyle(.plain).focused($isFocused).focusEffectDisabled().onKeyPress(.return) {
                    isImporterPresented = true
                    return .handled
                }
            case .passive: prompt
            }
        }.surface(isTargeted ? .selection(strength: .highlight) : .control(interactivity: interactivity), in: theme.radii.concentricShape(tier: .card)).fileDropBorder(
            isTargeted: isTargeted, theme: theme, idle: StrokeStyle(lineWidth: 1, dash: [5, 4])
        ).fileDropTarget(policy: policy, isTargeted: $isTargeted, onDrop: onDrop).focusVisibleRing(isFocused: isFocused, tier: .card).fileImporter(
            isPresented: $isImporterPresented, allowedContentTypes: policy.selectableTypes, allowsMultipleSelection: policy.allowsMultiple
        ) { result in _ = result.map { urls in policy.withAcceptedFiles(urls, url: \.self) { accepted in isEnabled && !accepted.isEmpty && onDrop(accepted) } } }.motionAnimation(
            theme.motion.animation(for: .micro), value: isTargeted
        ).trackFocusModality()
    }
}

extension FileDropZone where Content == DefaultFileDropPrompt {
    public init(
        _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, policy: FileDropPolicy = FileDropPolicy(), interactivity: SurfaceInteractivity = .interactive,
        onDrop: @escaping @MainActor ([URL]) -> Bool
    ) { self.init(policy: policy, interactivity: interactivity, onDrop: onDrop) { isTargeted in DefaultFileDropPrompt(title: title, subtitle: subtitle, isTargeted: isTargeted) } }
}

public struct DefaultFileDropPrompt: View {
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource?
    let isTargeted: Bool

    @Environment(\.theme) private var theme

    public var body: some View {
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
