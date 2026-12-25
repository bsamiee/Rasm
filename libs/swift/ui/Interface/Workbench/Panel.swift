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
    var systemImage: String?
    var size: PanelSize?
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry var workbenchPanel: PanelDescriptor? }

extension View {
    public func panel(
        _ title: LocalizedStringResource, systemImage: String? = nil, size: PanelSize? = nil, isDirty: Bool = false, isPinned: Bool = false, closePrompt: LocalizedStringResource? = nil,
        save: (@MainActor @Sendable () async throws(any Error) -> Void)? = nil, shouldClose: (@MainActor @Sendable () async -> Bool)? = nil
    ) -> some View {
        containerValue(
            \.workbenchPanel, PanelDescriptor(title: title, systemImage: systemImage, size: size, isDirty: isDirty, isPinned: isPinned, closePrompt: closePrompt, save: save, shouldClose: shouldClose))
    }
}
