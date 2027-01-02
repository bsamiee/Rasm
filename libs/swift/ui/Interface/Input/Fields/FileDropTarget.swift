private import CasePathsCore
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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
        self.targetedBorderWidth = targetedBorderWidth.flatMap(\.nonnegativeFinite)
        self.idleBorderWidth = idleBorderWidth.nonnegativeFinite ?? 1
        let dash = idleBorderDash.filter { segment in segment.isFinite && segment > 0 }
        self.idleBorderDash = dash.isEmpty ? [5, 4] : dash
        self.contentPadding = contentPadding.flatMap(\.nonnegativeFinite)
        self.promptSpacing = promptSpacing.flatMap(\.nonnegativeFinite)
        self.promptVerticalPadding = promptVerticalPadding.flatMap(\.nonnegativeFinite)
    }
}

public struct FileDropZone<Content: View>: View {
    private enum Prompt {
        case custom((Bool) -> Content)
        case standard(LocalizedStringResource, LocalizedStringResource?)
    }

    private let policy: FileDropPolicy
    private let isInteractive: Bool
    private let onDrop: @MainActor ([URL]) -> Bool
    private let prompt: Prompt

    @Environment(\.theme) private var theme
    @Environment(\.fileDropZoneMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled

    @State private var isTargeted = false
    private struct Import {
        let id = UUID()
        var isPresented = true
    }
    @State private var importer: Import?
    @State private var refusal: FieldValidation = .valid
    @State private var attempt: UUID?

    @FocusState private var isFocused: Bool

    public init(policy: FileDropPolicy = FileDropPolicy(), isInteractive: Bool = true, onDrop: @escaping @MainActor ([URL]) -> Bool, @ContentBuilder content: @escaping (_ isTargeted: Bool) -> Content)
    { self.init(policy: policy, isInteractive: isInteractive, onDrop: onDrop, prompt: .custom(content)) }

    private init(policy: FileDropPolicy, isInteractive: Bool, onDrop: @escaping @MainActor ([URL]) -> Bool, prompt: Prompt) {
        (self.policy, self.isInteractive, self.onDrop, self.prompt) = (policy, isInteractive, onDrop, prompt)
    }

    public var body: some View {
        let content = Group {
            switch prompt {
            case .custom(let content): content(isTargeted)
            case .standard(let title, let subtitle): DefaultFileDropPrompt(title: title, subtitle: subtitle, isTargeted: isTargeted)
            }
        }.frame(maxWidth: .infinity).padding(metrics.contentPadding ?? theme.spacing.md)
        let request = importer?.id
        return Group {
            if isInteractive {
                let picker = Button {
                    importer = Import()
                } label: {
                    content.contentShape(Rectangle())
                }.buttonStyle(.plain).onFieldKey([.return], phases: .down) { press in
                    let previous = importer?.id
                    importer = isEnabled && press.heldModifiers.isEmpty ? Import() : importer
                    return importer?.id != previous
                }
                destination(picker)
            } else {
                destination(content.focusable(isEnabled, interactions: .edit))
            }
        }.surface(isTargeted ? .wash(.highlight) : .control(isInteractive: isInteractive), in: theme.surfaceShape(.card)).fileDropBorder(isTargeted: isTargeted, showsIdleBorder: true).modifier(
            FilePromiseDropModifier(policy: policy, isTargeted: $isTargeted, admit: admit, onDrop: onDrop)
        ).focusVisibleRing(isFocused: isFocused, tier: .card).fileImporter(
            isPresented: Binding(get: { importer?.isPresented == true }, set: { importer?.isPresented = $0 }), allowedContentTypes: policy.selectableTypes,
            allowsMultipleSelection: policy.allowsMultiple,
            onCompletion: { result in
                switch result {
                case _ where request == nil || request != importer?.id || !isEnabled || !isInteractive: return
                case .success(let urls): receive(urls)
                case .failure(let error): admit()(error)
                }
            }, onCancellation: { importer = request == importer?.id ? nil : importer }
        ).modifier(FieldCaption()).fieldValidation(refusal).onChange(of: isInteractive, dismissPicker).onChange(of: isEnabled, retire).onChange(of: policy, retire).onDisappear(perform: retire)
            .motionAnimation(.micro, value: isTargeted)
    }

    private func destination(_ control: some View) -> some View {
        control.focused($isFocused).focusEffectDisabled().pasteDestination(for: URL.self, action: receive) { urls in isEnabled ? urls.filter(\.isFileURL) : [] }
    }

    private func dismissPicker() { importer = nil }
    private func retire() {
        dismissPicker()
        attempt = nil
    }

    private func admit() -> @MainActor (any Error) -> Void {
        dismissPicker()
        let id = UUID()
        (attempt, refusal) = (id, .valid)
        return { error in refusal = attempt == id ? refusal.merging(with: .invalid(Text(verbatim: error.localizedDescription))) : refusal }
    }

    private func receive(_ urls: [URL]) {
        _ = admit()
        _ = policy.deliver(isEnabled ? urls : [], to: onDrop)
    }
}

extension FileDropZone where Content == Never {
    public init(
        _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, policy: FileDropPolicy = FileDropPolicy(), isInteractive: Bool = true, onDrop: @escaping @MainActor ([URL]) -> Bool
    ) { self.init(policy: policy, isInteractive: isInteractive, onDrop: onDrop, prompt: .standard(title, subtitle)) }
}

private struct DefaultFileDropPrompt: View {
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource?
    let isTargeted: Bool

    @Environment(\.theme) private var theme
    @Environment(\.fileDropZoneMetrics) private var metrics

    var body: some View {
        let (variant, color): (SymbolVariants, AdaptiveColor) = isTargeted ? (.fill, theme.colors.accent) : (.none, theme.colors.secondary)
        VStack(spacing: metrics.promptSpacing ?? theme.spacing.xs) {
            Image(systemName: theme.symbols.drop.name).symbolVariant(variant).font(theme.typography.title2).foregroundStyle(color).accessibilityHidden(true)

            Text(title).textRole(.headline).foregroundStyle(theme.colors.primary)

            subtitle.map { subtitle in Text(subtitle).font(theme.typography.caption).foregroundStyle(theme.colors.secondary) }
        }.multilineTextAlignment(.center).padding(.vertical, metrics.promptVerticalPadding ?? theme.spacing.sm)
    }
}

private struct FileDropBorderModifier: ViewModifier {
    let isTargeted: Bool
    let showsIdleBorder: Bool

    @Environment(\.theme) private var theme
    @Environment(\.fileDropZoneMetrics) private var metrics
    @Environment(\.focusRingWidth) private var focusRingWidth

    func body(content: Content) -> some View {
        let targetedWidth = metrics.targetedBorderWidth ?? focusRingWidth
        let border: (color: AdaptiveColor, style: StrokeStyle)? =
            switch (isTargeted, showsIdleBorder) {
            case (true, _) where targetedWidth > 0: (theme.colors.accent, StrokeStyle(lineWidth: targetedWidth))
            case (false, true) where metrics.idleBorderWidth > 0: (theme.colors.border, StrokeStyle(lineWidth: metrics.idleBorderWidth, dash: metrics.idleBorderDash))
            case (true, _), (false, true), (false, false): nil
            }
        return content.overlay {
            border.map { border in theme.surfaceShape(.card).stroke(border.color, style: border.style).padding(border.style.lineWidth / 2) }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct FileDropOverlayModifier: ViewModifier {
    let policy: FileDropPolicy
    let isEnabled: Bool
    let onFailure: (@MainActor (any Error) -> Void)?
    let onDrop: @MainActor ([URL]) -> Bool

    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content.fileDropTarget(policy: policy, isEnabled: isEnabled, isTargeted: $isTargeted, onFailure: onFailure, onDrop: onDrop).fileDropBorder(isTargeted: isTargeted)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fileDropZoneMetrics = FileDropZoneMetrics.standard }

extension View {
    public func fileDropZoneOverlay(
        policy: FileDropPolicy = FileDropPolicy(), isEnabled: Bool = true, onFailure: (@MainActor (any Error) -> Void)? = nil, onDrop: @escaping @MainActor ([URL]) -> Bool
    ) -> some View { modifier(FileDropOverlayModifier(policy: policy, isEnabled: isEnabled, onFailure: onFailure, onDrop: onDrop)) }

    fileprivate func fileDropBorder(isTargeted: Bool, showsIdleBorder: Bool = false) -> some View { modifier(FileDropBorderModifier(isTargeted: isTargeted, showsIdleBorder: showsIdleBorder)) }
}
