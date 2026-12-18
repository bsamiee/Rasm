public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FileDropZoneMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var targetedBorderWidth: CGFloat?
    public var idleBorderWidth: CGFloat
    public var idleBorderDash: [CGFloat]
    public var contentPadding: CGFloat?
    public var promptSpacing: CGFloat?
    public var promptVerticalPadding: CGFloat?

    public init(
        targetedBorderWidth: CGFloat? = nil, idleBorderWidth: CGFloat = 1, idleBorderDash: [CGFloat] = [5, 4], contentPadding: CGFloat? = nil, promptSpacing: CGFloat? = nil,
        promptVerticalPadding: CGFloat? = nil
    ) {
        self.targetedBorderWidth = targetedBorderWidth.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.idleBorderWidth = idleBorderWidth.isFinite && idleBorderWidth >= 0 ? idleBorderWidth : 1
        let dash = idleBorderDash.filter { segment in segment.isFinite && segment > 0 }
        self.idleBorderDash = dash.isEmpty ? [5, 4] : dash
        self.contentPadding = contentPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.promptSpacing = promptSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.promptVerticalPadding = promptVerticalPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fileDropZoneMetrics = FileDropZoneMetrics.standard }

extension View {
    public func fileDropZoneMetrics(_ metrics: FileDropZoneMetrics) -> some View { environment(\.fileDropZoneMetrics, metrics) }

    public func fileDropZoneOverlay(policy: FileDropPolicy = FileDropPolicy(), isEnabled: Bool = true, onDrop: @escaping @MainActor ([URL]) -> Bool) -> some View {
        modifier(FileDropOverlayModifier(policy: policy, isEnabled: isEnabled, onDrop: onDrop))
    }

    fileprivate func fileDropBorder(isTargeted: Bool, showsIdleBorder: Bool = false) -> some View { modifier(FileDropBorderModifier(isTargeted: isTargeted, showsIdleBorder: showsIdleBorder)) }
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
    @Environment(\.fileDropZoneMetrics) private var metrics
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
        }.frame(maxWidth: .infinity).padding(metrics.contentPadding ?? theme.spacing.md)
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
        }.surface(isTargeted ? .selection(strength: .highlight) : .control(interactivity: interactivity), in: theme.surfaceShape(.card)).fileDropBorder(isTargeted: isTargeted, showsIdleBorder: true)
            .fileDropTarget(policy: policy, isTargeted: $isTargeted, onDrop: onDrop).focusVisibleRing(isFocused: isFocused, tier: .card).fileImporter(
                isPresented: $isImporterPresented, allowedContentTypes: policy.selectableTypes, allowsMultipleSelection: policy.allowsMultiple
            ) { result in
                switch result {
                case .success(let urls): _ = policy.withAcceptedFiles(urls, url: \.self) { accepted in isEnabled && !accepted.isEmpty && onDrop(accepted) }
                case .failure: ()
                }
            }.onChange(of: isEnabled) { _, enabled in isImporterPresented = enabled && isImporterPresented }.motionAnimation(.micro, value: isTargeted)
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
    @Environment(\.fileDropZoneMetrics) private var metrics

    var body: some View {
        VStack(spacing: metrics.promptSpacing ?? theme.spacing.xs) {
            Image(systemName: "tray.and.arrow.down").symbolVariant(isTargeted ? .fill : .none).font(theme.typography.title2).foregroundStyle(isTargeted ? theme.colors.accent : theme.colors.secondary)
                .accessibilityHidden(true)

            Text(title).font(theme.typography.headline).foregroundStyle(theme.colors.primary)

            subtitle.map { subtitle in Text(subtitle).font(theme.typography.caption).foregroundStyle(theme.colors.secondary) }
        }.multilineTextAlignment(.center).padding(.vertical, metrics.promptVerticalPadding ?? theme.spacing.sm)
    }
}

private struct FileDropBorderModifier: ViewModifier {
    let isTargeted: Bool
    let showsIdleBorder: Bool

    @Environment(\.theme) private var theme
    @Environment(\.fileDropZoneMetrics) private var metrics
    @Environment(\.effectiveColorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let targetedWidth = metrics.targetedBorderWidth ?? theme.controls.focusRingWidth(for: contrast)
        let style: StrokeStyle? =
            switch (isTargeted, showsIdleBorder) {
            case (true, _) where targetedWidth > 0: StrokeStyle(lineWidth: targetedWidth)
            case (false, true) where metrics.idleBorderWidth > 0: StrokeStyle(lineWidth: metrics.idleBorderWidth, dash: metrics.idleBorderDash)
            default: nil
            }
        return content.overlay {
            style.map { style in theme.surfaceShape(.card).stroke(isTargeted ? theme.colors.accent : theme.colors.border, style: style).padding(style.lineWidth / 2) }.allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct FileDropOverlayModifier: ViewModifier {
    let policy: FileDropPolicy
    let isEnabled: Bool
    let onDrop: @MainActor ([URL]) -> Bool

    @State private var isTargeted = false

    func body(content: Content) -> some View { content.fileDropTarget(policy: policy, isEnabled: isEnabled, isTargeted: $isTargeted, onDrop: onDrop).fileDropBorder(isTargeted: isTargeted) }
}
