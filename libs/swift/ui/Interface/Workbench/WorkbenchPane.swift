internal import AppKit
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct WorkbenchPaneSize: Equatable, Sendable {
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

@MemberwiseInit(.public) public struct WorkbenchPaneDescriptor: Sendable {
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

    public var title: LocalizedStringResource
    public var detail: LocalizedStringResource? = nil
    public var systemImage: String? = nil
    public var size: WorkbenchPaneSize? = nil
    public var isBusy: Bool = false
    public var isDirty: Bool = false
    public var isPinned: Bool = false
    public var closePrompt: LocalizedStringResource? = nil
    public var save: (@MainActor @Sendable () async throws(any Error) -> Void)? = nil
    public var shouldClose: (@MainActor @Sendable () async -> Bool)? = nil

    init(describing subject: some Any) { self.init(title: "\(String(describing: subject))") }

    var closeTitle: LocalizedStringResource { LocalizedStringResource("Close \(String(localized: title))", bundle: .module) }

    // --- [CLOSING]

    private var question: CloseQuestion? {
        let cancel = Overlay.Answer(LocalizedStringResource.cancel, role: .cancel, value: CloseAnswer.cancel)
        return switch (isDirty, closePrompt) {
        case (true, let prompt):
            CloseQuestion(
                title: prompt ?? LocalizedStringResource("Do you want to save the changes made to “\(String(localized: title))”?", bundle: .module),
                message: LocalizedStringResource("Your changes will be lost if you don’t save them.", bundle: .module),
                answers: (save == nil ? [] : [Overlay.Answer(LocalizedStringResource.save, value: .save)]) + [
                    Overlay.Answer(LocalizedStringResource("Don't Save", bundle: .module), role: .destructive, value: .discard), cancel
                ])
        case (false, let prompt?): CloseQuestion(title: prompt, message: nil, answers: [Overlay.Answer(LocalizedStringResource.close, value: .discard), cancel])
        case (false, nil): nil
        }
    }

    @MainActor func permitsClose(ask: (CloseQuestion) async -> CloseAnswer?, report: (any Error) async -> Void) async -> Bool { await Self.permitsClose({ self }, ask: ask, report: report) }

    @MainActor static func permitsClose(_ latest: @escaping @MainActor () -> Self?, ask: (CloseQuestion) async -> CloseAnswer?, report: (any Error) async -> Void) async -> Bool {
        let current = { @MainActor in Task.isCancelled ? nil : latest().flatMap { $0.isPinned ? nil : $0 } }
        switch current() {
        case let asked?:
            let answer: CloseAnswer? =
                switch asked.question {
                case let question?: await ask(question)
                case nil: .discard
                }
            let (isSettled, coversChanges) = await settle(answer, for: asked, current, report)
            let isAllowed = isSettled ? await current()?.shouldClose?() ?? true : false
            let remaining = current()
            return switch (isAllowed, remaining) {
            case (true, let panel?) where panel.isDirty && !coversChanges: await permitsClose(latest, ask: ask, report: report)
            case (true, .some): true
            case (false, _), (_, nil): false
            }
        case nil: return false
        }
    }

    @MainActor private static func settle(
        _ answer: CloseAnswer?, for asked: Self, _ current: @MainActor () -> Self?, _ report: (any Error) async -> Void
    ) async -> (isSettled: Bool, coversChanges: Bool) {
        switch (answer, current()?.save) {
        case (.save, let save?):
            do {
                try await save()
                return (true, true)
            } catch is CancellationError { return (false, false) } catch {
                await report(error)
                return (false, false)
            }
        case (.discard, _): return (true, asked.isDirty)
        case (.save, nil), (.cancel, _), (nil, _): return (false, false)
        }
    }
}

struct WorkbenchPaneLabel: View {
    let panel: WorkbenchPaneDescriptor
    var spacing: CGFloat?
    var isPreview = false

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: spacing.length(or: theme.spacing.xs)) {
            if panel.isBusy { ProgressView().controlSize(.mini).accessibilityLabel(Text(.inProgress)) } else { panel.systemImage.map { Image(systemName: $0).accessibilityHidden(true) } }
            Text(panel.title).italic(isPreview).lineLimit(1).truncationMode(.middle).helpWhenTruncated(Text(panel.title))
            panel.detail.map { detail in Text(detail).monospacedDigit().foregroundStyle(theme.colors.secondary).lineLimit(1).layoutPriority(1) }
            panel.isDirty ? Image(systemName: "circle.fill").font(.system(size: theme.controls.dirtyIndicatorSize)).accessibilityLabel(Text(.unsavedChanges)) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry var workbenchPane: WorkbenchPaneDescriptor? }

extension View { public func workbenchPane(_ descriptor: WorkbenchPaneDescriptor) -> some View { containerValue(\.workbenchPane, descriptor) } }
