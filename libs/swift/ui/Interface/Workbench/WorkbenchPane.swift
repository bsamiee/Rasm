internal import AppKit
public import CoreFoundation
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct WorkbenchMetrics: Hashable, Sendable {
    public enum CloseVisibility: String, Codable, Sendable {
        case always
        case engaged
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Header: Hashable, Sendable {
        public var material: SurfaceStyle.Thickness = .bar
        public var horizontalPadding: CGFloat? = nil
        public var verticalPadding: CGFloat? = nil
        public var itemSpacing: CGFloat? = nil
        public var labelSpacing: CGFloat? = nil
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Tab: Hashable, Sendable {
        public var material: SurfaceStyle.Thickness = .bar
        public var barPadding: CGFloat? = nil
        public var spacing: CGFloat? = nil
        public var horizontalPadding: CGFloat? = nil
        public var verticalPadding: CGFloat? = nil
        public var contentSpacing: CGFloat? = nil
        public var labelSpacing: CGFloat? = nil
        public var cornerRadius: CGFloat? = nil
        public var closeVisibility: CloseVisibility = .always
        public var closeWidth: CGFloat? = nil
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct DropZone: Hashable, Sendable {
        public var edgeFraction: CGFloat = 0.25
        public var previewOpacity: Double? = nil

        var band: CGFloat { edgeFraction.isFinite ? edgeFraction[within: 0...0.5] : Self().edgeFraction }

        func opacity(or fallback: Double) -> Double { previewOpacity.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } ?? fallback }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Divider: Hashable, Sendable {
        public var hitHalo: CGFloat = 3
        public var accessibilityStep: CGFloat = 0.05
        public var resizeDuration: TimeInterval? = nil

        var halo: CGFloat { hitHalo.nonnegativeFinite ?? Self().hitHalo }
        var step: CGFloat { accessibilityStep.positiveFinite.map { min(1, $0) } ?? Self().accessibilityStep }

        func duration(or fallback: TimeInterval) -> TimeInterval { resizeDuration.flatMap(\.nonnegativeFinite) ?? fallback }
    }

    public static let standard = Self()

    public var header: Header = .init()
    public var tab: Tab = .init()
    public var dropZone: DropZone = .init()
    public var divider: Divider = .init()
}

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
        let asked = current()
        let answer: CloseAnswer? =
            switch asked?.question {
            case let question?: await ask(question)
            case nil: asked == nil ? nil : .discard
            }
        switch (answer, current()?.save) {
        case (.save, let save?):
            do { try await save() } catch is CancellationError { return false } catch where current() == nil { return false } catch {
                await report(error)
                return false
            }
        case (.discard, _): break
        case (.save, nil), (.cancel, _), (nil, _): return false
        }
        let needsAnswer = { @MainActor (panel: Self) in panel.isDirty && asked?.isDirty != true }
        switch current() {
        case let panel? where needsAnswer(panel): return await permitsClose(latest, ask: ask, report: report)
        case let panel?:
            let allowed = await panel.shouldClose?() ?? true
            return switch allowed ? current() : nil {
            case let remaining? where needsAnswer(remaining): await permitsClose(latest, ask: ask, report: report)
            case .some: true
            case nil: false
            }
        case nil: return false
        }
    }
}

struct WorkbenchPaneLabel: View {
    let panel: WorkbenchPaneDescriptor
    var spacing: CGFloat?
    var isPreview = false

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: spacing?.nonnegativeFinite ?? theme.spacing.xs) {
            panel.isBusy ? ProgressView().controlSize(.mini).accessibilityLabel(Text(.inProgress)) : nil
            (panel.isBusy ? nil : panel.systemImage).map { Image(systemName: $0).accessibilityHidden(true) }
            Text(panel.title).italic(isPreview).lineLimit(1).truncationMode(.middle).helpWhenTruncated(Text(panel.title))
            panel.detail.map { detail in Text(detail).monospacedDigit().foregroundStyle(theme.colors.secondary).lineLimit(1).layoutPriority(1) }
            panel.isDirty ? Image(systemName: "circle.fill").font(.system(size: theme.controls.dirtyIndicatorSize)).accessibilityLabel(Text(.unsavedChanges)) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var workbenchMetrics: WorkbenchMetrics = .standard }

extension ContainerValues { @Entry var workbenchPane: WorkbenchPaneDescriptor? }

extension View { public func workbenchPane(_ descriptor: WorkbenchPaneDescriptor) -> some View { containerValue(\.workbenchPane, descriptor) } }
