internal import AppKit
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PanelSize: Equatable, Sendable {
    private static let keepsWidthHoldingPriority: Float = NSLayoutConstraint.Priority.defaultLow.rawValue + 10

    let minimum: CGFloat
    let maximum: CGFloat
    let isCollapsible: Bool
    let collapsesWithWindow: Bool?
    let holdingPriority: Float?

    public static func range(_ range: ClosedRange<CGFloat>, isCollapsible: Bool = false, collapsesWithWindow: Bool? = nil, keepsWidth: Bool = false, holdingPriority: Float? = nil) -> Self {
        let priority =
            holdingPriority.flatMap { priority in priority.isFinite ? min(max(1, priority), NSLayoutConstraint.Priority.required.rawValue) : nil }
            ?? (keepsWidth ? Self.keepsWidthHoldingPriority : nil)
        return Self(
            minimum: range.lowerBound.isFinite ? max(0, range.lowerBound) : NSSplitViewItem.unspecifiedDimension,
            maximum: range.upperBound.isFinite ? max(0, range.upperBound) : NSSplitViewItem.unspecifiedDimension, isCollapsible: isCollapsible, collapsesWithWindow: collapsesWithWindow,
            holdingPriority: priority)
    }
}

struct PanelDescriptor: Sendable {
    enum CloseAnswer: Hashable, Sendable {
        case save
        case discard
        case cancel
    }

    struct CloseQuestion: Sendable {
        let title: LocalizedStringResource
        let message: LocalizedStringResource?
        let answers: [Overlay.Answer<CloseAnswer>]
    }

    var title: LocalizedStringResource
    var detail: LocalizedStringResource?
    var systemImage: String?
    var size: PanelSize?
    var isBusy = false
    var isDirty = false
    var isPinned = false
    var closePrompt: LocalizedStringResource?
    var save: (@MainActor @Sendable () async throws(any Error) -> Void)?
    var shouldClose: (@MainActor @Sendable () async -> Bool)?

    static func closeTitle(_ title: LocalizedStringResource) -> LocalizedStringResource { LocalizedStringResource("Close \(String(localized: title))", bundle: .module) }

    private var question: CloseQuestion? {
        let cancel = Overlay.Answer(LocalizedStringResource("Cancel", bundle: .module), role: .cancel, value: CloseAnswer.cancel)
        return switch (isDirty, closePrompt) {
        case (true, let prompt):
            CloseQuestion(
                title: prompt ?? LocalizedStringResource("Do you want to save the changes made to “\(String(localized: title))”?", bundle: .module),
                message: LocalizedStringResource("Your changes will be lost if you don’t save them.", bundle: .module),
                answers: (save == nil ? [] : [Overlay.Answer(LocalizedStringResource("Save", bundle: .module), value: .save)]) + [
                    Overlay.Answer(LocalizedStringResource("Don't Save", bundle: .module), role: .destructive, value: .discard), cancel
                ])
        case (false, let prompt?): CloseQuestion(title: prompt, message: nil, answers: [Overlay.Answer(LocalizedStringResource("Close", bundle: .module), value: .discard), cancel])
        case (false, nil): nil
        }
    }

    @MainActor func permitsClose(ask: (CloseQuestion) async -> CloseAnswer?, report: (any Error) async -> Void) async -> Bool {
        let answer: CloseAnswer? =
            switch (isPinned, question) {
            case (true, _): .cancel
            case (false, let question?): await ask(question)
            case (false, nil): .discard
            }
        let isSettled: Bool =
            switch answer {
            case .save: await isSaved(report)
            case .discard: true
            case .cancel, nil: false
            }
        return isSettled ? await shouldClose?() ?? true : false
    }

    @MainActor private func isSaved(_ report: (any Error) async -> Void) async -> Bool {
        do {
            try await save?()
            return true
        } catch is CancellationError { return false } catch {
            await report(error)
            return false
        }
    }
}

struct PanelLabel: View {
    let panel: PanelDescriptor
    var spacing: CGFloat?
    var isPreview = false

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: spacing ?? theme.spacing.xs) {
            switch panel.isBusy {
            case true: ProgressView().controlSize(.mini).accessibilityLabel(Text("In progress", bundle: .module))
            case false: panel.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
            }
            Text(panel.title).italic(isPreview).lineLimit(1).truncationMode(.middle).helpWhenTruncated(Text(panel.title))
            panel.detail.map { detail in Text(detail).monospacedDigit().foregroundStyle(theme.colors.secondary).lineLimit(1).layoutPriority(1) }
            panel.isDirty ? Image(systemName: "circle.fill").font(.system(size: theme.controls.dirtyIndicatorSize)).accessibilityLabel(Text("Unsaved Changes", bundle: .module)) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry var workbenchPanel: PanelDescriptor? }

extension View {
    public func panel(
        _ title: LocalizedStringResource, detail: LocalizedStringResource? = nil, systemImage: String? = nil, size: PanelSize? = nil, isBusy: Bool = false, isDirty: Bool = false,
        isPinned: Bool = false, closePrompt: LocalizedStringResource? = nil, save: (@MainActor @Sendable () async throws(any Error) -> Void)? = nil,
        shouldClose: (@MainActor @Sendable () async -> Bool)? = nil
    ) -> some View {
        containerValue(
            \.workbenchPanel,
            PanelDescriptor(
                title: title, detail: detail, systemImage: systemImage, size: size, isBusy: isBusy, isDirty: isDirty, isPinned: isPinned, closePrompt: closePrompt, save: save, shouldClose: shouldClose
            ))
    }
}
