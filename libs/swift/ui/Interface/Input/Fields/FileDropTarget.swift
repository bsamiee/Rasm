internal import Appearance
public import Foundation
public import Interaction
internal import Motion
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func fileDropZoneOverlay(
        policy: FileDropPolicy = FileDropPolicy(),
        promiseDestination: URL? = nil,
        isEnabled: Bool = true,
        onDrop: @escaping @MainActor ([URL]) -> Bool,
    ) -> some View {
        modifier(
            FileDropOverlayModifier(
                policy: policy,
                promiseDestination: promiseDestination,
                isEnabled: isEnabled,
                onDrop: onDrop,
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FileDropZone<Content: View>: View {
    private let policy: FileDropPolicy
    private let promiseDestination: URL?
    private let allowsBrowse: Bool
    private let onDrop: @MainActor ([URL]) -> Bool
    private let content: (Bool) -> Content

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var isTargeted = false
    @FocusState private var isFocused: Bool
    @State private var isImporterPresented = false

    public init(
        policy: FileDropPolicy = FileDropPolicy(),
        promiseDestination: URL? = nil,
        allowsBrowse: Bool = true,
        onDrop: @escaping @MainActor ([URL]) -> Bool,
        @ContentBuilder content: @escaping (Bool) -> Content,
    ) {
        self.policy = policy
        self.promiseDestination = promiseDestination
        self.allowsBrowse = allowsBrowse
        self.onDrop = onDrop
        self.content = content
    }

    public var body: some View {
        let shape = theme.radii.concentricShape(tier: .card)
        let activeTarget = isTargeted && isEnabled

        let prompt = content(activeTarget)
            .frame(maxWidth: .infinity)
            .padding(theme.spacing.md)

        Group {
            if allowsBrowse {
                Button {
                    isImporterPresented = true
                } label: {
                    prompt.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($isFocused)
                .focusEffectDisabled()
                .onKeyPress(.return) {
                    guard isEnabled else { return .ignored }
                    isImporterPresented = true
                    return .handled
                }
            } else {
                prompt
            }
        }
        .surface(activeTarget ? .selection(strength: .highlight) : .control(interactivity: allowsBrowse ? .interactive : .passive), in: shape)
        .overlay {
            shape
                .stroke(
                    activeTarget ? theme.colors.accent : theme.colors.border,
                    style: StrokeStyle(lineWidth: activeTarget ? 2 : 1, dash: activeTarget ? [] : [5, 4]),
                )
                .padding(activeTarget ? 1 : 0.5)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .fileDropTarget(
            policy: policy,
            promiseDestination: promiseDestination,
            isEnabled: isEnabled,
            isTargeted: $isTargeted,
            onDrop: onDrop,
        )
        .focusVisibleRing(isFocused: isFocused, tier: .card)
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: policy.selectableTypes,
            allowsMultipleSelection: policy.allowsMultiple,
            onCompletion: handleImportedFiles,
        )
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: activeTarget)
        .trackFocusModality()
    }

    private func handleImportedFiles(_ result: Result<[URL], any Error>) {
        guard isEnabled, allowsBrowse, case .success(let urls) = result else { return }
        _ = policy.withAcceptedFiles(urls, url: { url in url }) { accepted in
            accepted.isEmpty ? false : onDrop(accepted)
        }
    }
}

extension FileDropZone where Content == DefaultFileDropPrompt {
    public init(
        title: LocalizedStringResource,
        subtitle: LocalizedStringResource? = nil,
        policy: FileDropPolicy = FileDropPolicy(),
        promiseDestination: URL? = nil,
        allowsBrowse: Bool = true,
        onDrop: @escaping @MainActor ([URL]) -> Bool = { _ in false },
    ) {
        self.init(
            policy: policy,
            promiseDestination: promiseDestination,
            allowsBrowse: allowsBrowse,
            onDrop: onDrop,
        ) { targeted in
            DefaultFileDropPrompt(
                title: title,
                isTargeted: targeted,
                subtitle: subtitle,
            )
        }
    }
}

public struct DefaultFileDropPrompt: View {
    private let title: LocalizedStringResource
    private let subtitle: LocalizedStringResource?
    private let isTargeted: Bool

    @Environment(\.theme) private var theme

    public init(
        title: LocalizedStringResource,
        isTargeted: Bool,
        subtitle: LocalizedStringResource? = nil,
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isTargeted = isTargeted
    }

    public var body: some View {
        VStack(spacing: theme.spacing.xs) {
            Image(systemName: isTargeted ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                .font(theme.typography.title2)
                .foregroundStyle(isTargeted ? theme.colors.accent : theme.colors.secondary)
                .accessibilityHidden(true)

            Text(title)
                .font(theme.typography.headline)
                .foregroundStyle(theme.colors.primary)

            if let subtitle {
                Text(subtitle)
                    .font(theme.typography.caption)
                    .foregroundStyle(theme.colors.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, theme.spacing.sm)
    }
}

private struct FileDropOverlayModifier: ViewModifier {
    let policy: FileDropPolicy
    let promiseDestination: URL?
    let isEnabled: Bool
    let onDrop: @MainActor ([URL]) -> Bool

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var environmentEnabled
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        let shape = theme.radii.concentricShape(tier: .card)
        content
            .fileDropTarget(
                policy: policy,
                promiseDestination: promiseDestination,
                isEnabled: isEnabled && environmentEnabled,
                isTargeted: $isTargeted,
                onDrop: onDrop,
            )
            .overlay {
                if isTargeted, isEnabled, environmentEnabled {
                    shape
                        .stroke(theme.colors.accent, lineWidth: 2)
                        .padding(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
