internal import AppKit
public import CoreGraphics
internal import Foundation
public import Interaction
public import PaperKit
public import PencilKit
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
private final class PaperMarkupEditor<ID: Hashable>: NSViewController, @MainActor PaperMarkupViewController.Delegate {
    // --- [HOSTING]

    @MainActor private struct Session {
        let paper: PaperMarkupViewController
        let undo = UndoManager()
        var accepted: PaperMarkup
    }

    private let layout = NSStackView()
    private let toolbar: MarkupToolbarViewController
    private var session: Session?
    private var field: EditableField<ID, PaperMarkup>?
    private var editingEnabled = false
    private var committing = false
    private var configureScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)?

    override var undoManager: UndoManager? { editingEnabled ? session?.undo : super.undoManager }

    init(
        maximumLinearExposure: CGFloat?,
        configureScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)?,
    ) {
        var features = FeatureSet.latest
        let derivedExposure = maximumLinearExposure ?? NSScreen.main?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
        features.colorMaximumLinearExposure = max(1.0, derivedExposure.isFinite ? derivedExposure : 1.0)
        self.toolbar = MarkupToolbarViewController(supportedFeatureSet: features)
        self.configureScroll = configureScroll
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func loadView() {
        layout.orientation = .vertical
        layout.distribution = .fill
        layout.spacing = 0
        view = layout
        addChild(toolbar)
        toolbar.view.setContentHuggingPriority(.defaultHigh, for: .vertical)
        layout.addArrangedSubview(toolbar.view)
    }

    func update(
        field: EditableField<ID, PaperMarkup>,
        current: PaperMarkup,
        isEnabled: Bool,
        configureScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)?,
    ) {
        loadViewIfNeeded()
        self.field = field
        editingEnabled = isEnabled
        self.configureScroll = configureScroll
        if !committing { synchronize(current) }
    }

    func detach() {
        field = nil
        replace(with: nil)
    }

    private func synchronize(_ markup: PaperMarkup?) {
        guard let markup else {
            replace(with: nil)
            return
        }
        guard let existing = session, existing.paper.delegate != nil, existing.accepted.id == markup.id else {
            replace(with: markup)
            return
        }
        let paper = existing.paper
        if !Self.matches(markup, existing.accepted) {
            paper.markup = markup
            session?.accepted = markup
        }
        configureScroll?(paper.scrollConfiguration)
        toolbar.delegate = editingEnabled ? paper : nil
        toolbar.view.isHidden = !editingEnabled
        if paper.isEditable != editingEnabled { paper.isEditable = editingEnabled }
    }

    private func replace(with markup: PaperMarkup?) {
        let previous = session
        let selection: Set<MarkupOrderedSet.ElementID> =
            if let previous, previous.accepted.id == markup?.id {
                previous.paper.selection
            } else {
                []
            }
        session = nil
        toolbar.delegate = nil
        if let previous {
            previous.paper.delegate = nil
            previous.paper.view.removeFromSuperview()
            previous.paper.removeFromParent()
            previous.undo.removeAllActions()
        }
        toolbar.view.isHidden = !editingEnabled || markup == nil
        guard let markup else { return }
        let paper = PaperMarkupViewController(markup: markup, supportedFeatureSet: toolbar.supportedFeatureSet)
        paper.isEditable = editingEnabled
        paper.indirectPointerTouchMode = toolbar.selectedIndirectPointerTouchMode
        paper.drawingTool = toolbar.selectedDrawingTool
        configureScroll?(paper.scrollConfiguration)
        session = Session(paper: paper, accepted: markup)
        addChild(paper)
        let canvas = paper.view
        layout.addArrangedSubview(canvas)
        canvas.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
        if !selection.isEmpty, let elements = paper.markup?.subelements {
            paper.selection = selection.filter { id in elements[id] != nil }
        }
        toolbar.delegate = editingEnabled ? paper : nil
        paper.delegate = self
    }

    // --- [EDITS]

    func paperMarkupViewControllerDidChangeMarkup(_ paper: PaperMarkupViewController) {
        guard !committing, let session, session.paper === paper, let field else { return }
        let edited = paper.markup
        guard !Self.matches(edited, session.accepted) else { return }

        committing = true
        defer { committing = false }
        let applied: PaperMarkup? =
            if editingEnabled, paper.isEditable, let edited, edited.id == session.accepted.id, Self.matches(field.value, session.accepted) {
                field.commit(edited, replacing: session.accepted)
            } else {
                nil
            }
        guard self.session?.paper === paper else { return }
        if let applied, Self.matches(edited, applied), Self.matches(paper.markup, applied), Self.matches(self.field?.value, applied) {
            self.session?.accepted = applied
            if paper.isEditable == editingEnabled { return }
        } else {
            paper.delegate = nil
            toolbar.delegate = nil
        }
        Task { @MainActor [weak self, weak paper] in
            guard let self, let paper, self.session?.paper === paper else { return }
            synchronize(self.field?.value)
        }
    }

    private static func matches(_ candidate: PaperMarkup?, _ expected: PaperMarkup) -> Bool {
        candidate?.id == expected.id && candidate == expected
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct PaperMarkupCanvas<ID: Hashable>: View {
    private let markup: EditableField<ID, PaperMarkup>
    private let maximumLinearExposure: CGFloat?
    private let configureScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)?

    public init(
        markup: EditableField<ID, PaperMarkup>,
        maximumLinearExposure: CGFloat? = nil,
        configureScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)? = nil,
    ) {
        self.markup = markup
        self.maximumLinearExposure = maximumLinearExposure.map { value in max(1.0, value.isFinite ? value : 1.0) }
        self.configureScroll = configureScroll
    }

    public var body: some View {
        if let current = markup.value {
            PaperMarkupSurface(
                markup: markup,
                current: current,
                maximumLinearExposure: maximumLinearExposure,
                configureScroll: configureScroll,
            )
            .id(markup.id)
            .id(current.id)
        }
    }
}

private struct PaperMarkupSurface<ID: Hashable>: NSViewControllerRepresentable {
    let markup: EditableField<ID, PaperMarkup>
    let current: PaperMarkup
    let maximumLinearExposure: CGFloat?
    let configureScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)?

    func makeNSViewController(context: Context) -> PaperMarkupEditor<ID> {
        let controller = PaperMarkupEditor<ID>(maximumLinearExposure: maximumLinearExposure, configureScroll: configureScroll)
        updateNSViewController(controller, context: context)
        return controller
    }

    func updateNSViewController(_ controller: PaperMarkupEditor<ID>, context: Context) {
        controller.update(
            field: markup,
            current: current,
            isEnabled: context.environment.isEnabled,
            configureScroll: configureScroll,
        )
    }

    static func dismantleNSViewController(_ controller: PaperMarkupEditor<ID>, coordinator _: Void) {
        controller.detach()
    }
}
