public import AppKit
public import CoreFoundation
internal import Encoding
public import Foundation
internal import Keyboard
internal import MemberwiseInit
public import SwiftUI
public import Tagged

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

    public var header: Header = .init()
    public var tab: Tab = .init()
    public var dropZone: DropZone = .init()
    public var divider: Divider = .init()
}

public enum WorkbenchCommand: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case closePanel
    case zoomPanel
    case equalizePanels
    case undoLayoutChange
    case redoLayoutChange
    case previousPanel
    case nextPanel
    case extendPanelLeft
    case extendPanelRight
    case extendPanelUp
    case extendPanelDown
    case resetPanelLayout
    case newTab
    case reopenClosedTab
    case closeTab
    case closeOtherTabs
    case moveTabBackward
    case moveTabForward
    case goBackInTabs
    case goForwardInTabs
    case previousTab
    case nextTab

    private static let reversedTab: [CommandShortcut] =
        [.key(.tab, modifiers: [.control, .shift])] + (PhysicalShortcut(SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.control, .shift])).map { [.physical($0)] } ?? [])

    public static let standardShortcuts = Dictionary(uniqueKeysWithValues: allCases.lazy.map { ($0, $0.spec.shortcuts) })

    fileprivate var spec: (title: LocalizedStringResource, symbol: KeyPath<ControlSymbols, SystemSymbol>?, shortcuts: [CommandShortcut]) {
        switch self {
        case .closePanel: (.closePanel, \.close, [])
        case .zoomPanel: (.zoomPanel, \.zoomIn, [])
        case .equalizePanels: (.equalizePanels, \.equalize, [])
        case .undoLayoutChange: (.undoLayoutChange, \.undo, [])
        case .redoLayoutChange: (.redoLayoutChange, \.redo, [])
        case .previousPanel: (.previousPanel, nil, [])
        case .nextPanel: (.nextPanel, nil, [])
        case .extendPanelLeft: (.extendPanelLeft, nil, [.key(.leftArrow, modifiers: [.control, .command])])
        case .extendPanelRight: (.extendPanelRight, nil, [.key(.rightArrow, modifiers: [.control, .command])])
        case .extendPanelUp: (.extendPanelUp, nil, [.key(.upArrow, modifiers: [.control, .command])])
        case .extendPanelDown: (.extendPanelDown, nil, [.key(.downArrow, modifiers: [.control, .command])])
        case .resetPanelLayout: (.resetPanelLayout, \.reset, [])
        case .newTab: (.newTab, \.add, [.key("t")])
        case .reopenClosedTab: (.reopenClosedTab, nil, [.key("t", modifiers: [.command, .shift])])
        case .closeTab: (.closeTab, \.close, [.key("w")])
        case .closeOtherTabs: (.closeOtherTabs, nil, [.key("w", modifiers: [.command, .option])])
        case .moveTabBackward: (.moveTabBackward, nil, [])
        case .moveTabForward: (.moveTabForward, nil, [])
        case .goBackInTabs: (.goBackInTabs, nil, [])
        case .goForwardInTabs: (.goForwardInTabs, nil, [])
        case .previousTab: (.previousTab, nil, Self.reversedTab)
        case .nextTab: (.nextTab, nil, [.key(.tab, modifiers: .control)])
        }
    }
}

enum WorkbenchScope: Int {
    case pane = 1
    case tab

    func depth(under outer: Int?) -> Int? { outer.map { $0 + rawValue } }
}

@MemberwiseInit(.public) public struct WorkbenchConfiguration: Sendable {
    public var panelCommands: CommandPlacement = .after(.sidebar)
    public var tabCommands: CommandPlacement = .after(.saveItem)
    public var commandNamespace: String = "interface.workbench"
    public var shortcuts: [WorkbenchCommand: [CommandShortcut]] = WorkbenchCommand.standardShortcuts
    public var sceneBridging: NSHostingSceneBridgingOptions = []
    public var retainedTabs: Int = 6
    public var splitRatio: Double = 0.5
    public var dividerStyle: NSSplitView.DividerStyle = .thin
    public var dividerColor: AdaptiveColor? = nil
    public var activeDividerColor: AdaptiveColor? = nil
    public var dividerFeedback: NSHapticFeedbackManager.FeedbackPattern? = .alignment
    public var dividerHelp: LocalizedStringResource? = nil

    public func id(of command: WorkbenchCommand) -> Command.ID { Command.ID(rawValue: "\(commandNamespace).\(command.rawValue)") }

    func visibilityID(of pane: some CustomStringConvertible) -> Command.ID { Command.ID(rawValue: "\(commandNamespace).visibility.\(pane)") }

    func command(
        _ name: WorkbenchCommand, in symbols: ControlSymbols, title: LocalizedStringResource? = nil, symbol: SystemSymbol? = nil, alternate: Command.Alternate? = nil, isEnabled: Bool = true,
        recordsRecent: Bool = true, action: (@MainActor @Sendable () async throws(any Error) -> Void)?
    ) -> Command {
        let spec = name.spec
        let icon = symbol ?? spec.symbol.map { symbols[keyPath: $0] }
        return Command(
            id(of: name), title ?? spec.title, icon: icon.map { .artwork(.symbol($0)) }, shortcuts: shortcuts[name] ?? [], alternate: alternate, isEnabled: isEnabled, recordsRecent: recordsRecent,
            action: action)
    }
}

@MemberwiseInit(.public) public struct WorkbenchPaneSize: Equatable, Sendable {
    @Init(label: "_") public var thickness: ClosedRange<CGFloat>? = nil
    public var automaticMaximum: CGFloat? = nil
    public var holdingPriority: NSLayoutConstraint.Priority = .defaultLow
    public var isCollapsible: Bool = false
    public var collapsesWithWindow: Bool? = nil
    public var isSpringLoaded: Bool? = nil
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
        let answers: [Overlay.PromptAction<CloseAnswer>]
    }

    public var title: LocalizedStringResource
    public var detail: LocalizedStringResource? = nil
    public var icon: SymbolSource? = nil
    public var size: WorkbenchPaneSize? = nil
    public var isBusy: Bool = false
    public var isDirty: Bool = false
    public var isPinned: Bool = false
    public var closePrompt: LocalizedStringResource? = nil
    public var save: (@MainActor @Sendable () async throws(any Error) -> Void)? = nil
    public var shouldClose: (@MainActor @Sendable () async -> Bool)? = nil

    static var untitled: Self { Self(title: LocalizedStringResource("Untitled", bundle: .module)) }

    var closeTitle: LocalizedStringResource { LocalizedStringResource("Close \(title)", bundle: .module) }

    private var question: CloseQuestion? {
        let cancel = Overlay.PromptAction(LocalizedStringResource.cancel, role: .cancel, value: CloseAnswer.cancel)
        return switch (isDirty, closePrompt) {
        case (true, let prompt):
            CloseQuestion(
                title: prompt ?? LocalizedStringResource("Do you want to save the changes made to “\(title)”?", bundle: .module),
                message: LocalizedStringResource("Your changes will be lost if you don’t save them.", bundle: .module),
                answers: (save == nil ? [] : [Overlay.PromptAction(LocalizedStringResource.save, value: .save)]) + [
                    Overlay.PromptAction(LocalizedStringResource("Don't Save", bundle: .module), role: .destructive, value: .discard), cancel
                ])
        case (false, let prompt?): CloseQuestion(title: prompt, message: nil, answers: [Overlay.PromptAction(LocalizedStringResource.close, value: .discard), cancel])
        case (false, nil): nil
        }
    }

    @MainActor static func permitsClose(_ latest: @escaping @MainActor () -> Self?, ask: (CloseQuestion) async -> CloseAnswer?, report: (any Error) async -> Void) async -> Bool {
        let current = { @MainActor in Task.isCancelled ? nil : latest().flatMap { $0.isPinned ? nil : $0 } }
        let asked = current()
        let answer: CloseAnswer? =
            switch asked?.question {
            case let question?: await ask(question)
            case nil: asked == nil ? nil : .discard
            }
        let isSettled: Bool
        switch (answer, current()?.save) {
        case (.save, let save?):
            do {
                try await save()
                isSettled = true
            } catch is CancellationError { isSettled = false } catch where current() == nil { isSettled = false } catch {
                await report(error)
                isSettled = false
            }
        case (.discard, _): isSettled = true
        case (.save, nil), (.cancel, _), (nil, _): isSettled = false
        }
        let needsAnswer = { @MainActor (panel: Self) in panel.isDirty && asked?.isDirty != true }
        switch (isSettled, current()) {
        case (true, let panel?) where needsAnswer(panel): return await permitsClose(latest, ask: ask, report: report)
        case (true, let panel?):
            let allowed = await panel.shouldClose?() ?? true
            return switch (allowed, current()) {
            case (true, let remaining?) where needsAnswer(remaining): await permitsClose(latest, ask: ask, report: report)
            case (true, .some): true
            case (false, _), (true, nil): false
            }
        case (false, _), (true, nil): return false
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
            switch (panel.isBusy, panel.icon) {
            case (true, _): ProgressView().controlSize(.mini).accessibilityLabel(Text(.inProgress))
            case (false, let icon?): Glyph(icon)
            case (false, nil): EmptyView()
            }
            Text(panel.title).italic(isPreview).lineLimit(1).truncationMode(.middle).helpWhenTruncated(Text(panel.title))
            panel.detail.map { detail in Text(detail).monospacedDigit().foregroundStyle(theme.colors.secondary).lineLimit(1).layoutPriority(1) }
            panel.isDirty ? theme.symbols.modified.resolved.image.font(.system(size: theme.controls.dirtyIndicatorSize)).accessibilityLabel(Text(.unsavedChanges)) : nil
            panel.isPinned ? theme.symbols.pinned.resolved.image.accessibilityLabel(Text(.pinned)) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var workbenchMetrics = WorkbenchMetrics()
    @Entry public var workbenchConfiguration = WorkbenchConfiguration()
}

extension ContainerValues { @Entry var workbenchPane: WorkbenchPaneDescriptor? }

extension View { public func workbenchPane(_ descriptor: WorkbenchPaneDescriptor) -> some View { containerValue(\.workbenchPane, descriptor) } }
