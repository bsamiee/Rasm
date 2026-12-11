internal import CoreGraphics
internal import Foundation
internal import Observation
internal import SwiftUI
internal import Windowing
internal import WindowLayout
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

private struct FlashToastContent: View {
    let title: String
    let subtitle: String?

    var body: some View {
        VStack(alignment: .center, spacing: 2) {
            Text(title)
                .font(.headline)
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }
}

@MainActor
@Observable
private final class ZoneEditorBox {
    var model: ZoneEditorModel

    init(model: ZoneEditorModel) {
        self.model = model
    }
}

private struct ZoneEditorPanelContent: View {
    let box: ZoneEditorBox
    let feedback: @Sendable (DesktopEvent) -> Void

    var body: some View {
        @Bindable var bindable = box
        VStack {
            ZoneLayoutEditorView(model: $bindable.model)
            HStack {
                Button("Cancel", role: .cancel) {
                    feedback(.zoneEditCancel)
                }
                Button("Apply") {
                    feedback(.zoneEditUpdate(layout: box.model.toZoneLayout(), selectedIndices: box.model.selectedZoneIndices))
                    feedback(.zoneEditCommit)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
final class HUDPresenter {
    private static let commandTitles = Dictionary(
        WindowCommand.catalog.map { entry in (entry.command, entry.title) },
        uniquingKeysWith: { first, _ in first },
    )

    private let clock: any Clock<Duration>
    private let feedback: @Sendable (DesktopEvent) -> Void
    private var captureTask: Task<Void, Never>?
    private lazy var radialController = RadialMenuOverlayController(onLeftClick: { [feedback] in
        feedback(.radialCycleAdvance)
    })
    private lazy var zonePreviewController = ZonePreviewOverlayController()
    private var focusBorderController: FocusBorderOverlayController?
    private lazy var stripPeekController = StripEdgePeekController<CGWindowID>()
    private var stripPeekPanel: SurfacePanel<StripEdgePeekOverlayView<CGWindowID>>?
    private lazy var switcherController = SwitcherPanelController<CGWindowID>()
    private var switcherPanel: SurfacePanel<SwitcherPanelView<CGWindowID>>?
    private var zoneEditorBox: ZoneEditorBox?
    private var zoneEditorPanel: SurfacePanel<ZoneEditorPanelContent>?
    private var flashPanel: SurfacePanel<FlashToastContent>?
    private var flashDismissTask: Task<Void, Never>?

    nonisolated init(clock: any Clock<Duration>, feedback: @escaping @Sendable (DesktopEvent) -> Void) {
        self.clock = clock
        self.feedback = feedback
    }

    func presentRadialMenu(
        state: RadialState,
        pointer: CGPoint,
        displayBounds: CGRect,
        isCenterSelected: Bool,
        policy: DesktopPolicy,
    ) {
        let descriptors = policy.radialSlotCommands.mapValues { command in
            RadialMenuSlotDescriptor(
                systemImage: "macwindow",
                title: Self.commandTitles[command] ?? "Window",
            )
        }
        radialController.updateConfiguration(
            RadialMenuOverlayConfiguration(
                lockRadialMenuToCenter: policy.lockRadialMenuToCenter,
                hideOnNoSelection: policy.hideOnNoSelection,
                metrics: policy.radialMetrics,
            ),
            slots: descriptors,
        )
        radialController.show(
            state: state,
            pointer: pointer,
            displayBounds: displayBounds,
            isCenterSelected: isCenterSelected,
        )
    }

    func hideRadialMenu() {
        radialController.hide()
    }

    func presentZonePreview(snapshot: ZonePreviewSnapshot, cursor: CGPoint?) {
        let localZones = snapshot.zoneRects.map { rect in
            rect.offsetBy(dx: -snapshot.canvasBounds.minX, dy: -snapshot.canvasBounds.minY)
        }
        let model = CanvasZoneModel(referenceSize: snapshot.canvasBounds.size, zones: localZones)
        let layout = ZoneLayout(name: "Preview", kind: .canvas(model), showSpacing: false, spacing: 0)
        zonePreviewController.presentZones(
            layout: layout,
            displayBounds: snapshot.canvasBounds,
            displayID: snapshot.displayID,
            activeIndices: snapshot.activeIndices,
            spannedIndices: snapshot.spannedIndices,
            guide: snapshot.guide,
            cursorLocation: cursor,
        )
    }

    func hideZonePreview() {
        zonePreviewController.dismiss()
    }

    func presentFocusBorder(_ target: FocusBorderTarget, connection: ServerConnection) {
        let controller = focusBorderController ?? FocusBorderOverlayController(connection: connection)
        focusBorderController = controller
        controller.show(target: target)
    }

    func hideFocusBorder() {
        focusBorderController?.hide()
    }

    func presentStripEdgePeeks(
        workspace: StripWorkspace<CGWindowID>,
        displayBounds: CGRect,
        otherDisplayBounds: [CGRect],
        gap: Double,
    ) {
        stripPeekController.workspace = workspace
        stripPeekController.displayFrame = displayBounds
        stripPeekController.otherDisplayFrames = otherDisplayBounds
        stripPeekController.gap = gap
        let panel =
            stripPeekPanel
            ?? stripPeekController.makeSurfacePanel(onCentered: { [feedback] workspace in
                guard workspace.columns.indices.contains(workspace.viewport.activeColumnIndex) else { return }
                feedback(.stripCentered(columnID: workspace.columns[workspace.viewport.activeColumnIndex].id))
            })
        stripPeekPanel = panel
        if stripPeekController.indicators.isEmpty {
            panel.dismiss(animated: false)
        } else {
            panel.show(at: .frame(displayBounds), size: displayBounds.size)
        }
    }

    func hideStripEdgePeeks() {
        stripPeekPanel?.dismiss(animated: false)
    }

    func presentSwitcher(_ state: SwitcherState<CGWindowID>, capture: CaptureService) {
        if let existingIndex = switcherController.profiles.firstIndex(where: { profile in profile.slot == state.profile.slot }) {
            switcherController.profiles[existingIndex] = state.profile
        } else {
            switcherController.profiles.append(state.profile)
        }
        switcherController.activeSlot = state.profile.slot
        switcherController.query = state.query
        switcherController.update(candidates: state.items)
        if let selected = state.selectedCandidate {
            switcherController.selectCandidate(selected.id)
        }
        let panel =
            switcherPanel
            ?? switcherController.makeSurfacePanel(
                onActivate: { [feedback] candidate in
                    feedback(.switcherSelect(candidate.id))
                    feedback(.switcherCommit)
                },
                onInlineAction: { [feedback] action, candidate in
                    feedback(.switcherSelect(candidate.id))
                    feedback(.execute(command: .switcherAction(action: action), target: .window(id: candidate.id)))
                },
            )
        switcherPanel = panel
        panel.show(at: .center())
        let visible = Set(state.items.map(\.id))
        switcherController.thumbnails = switcherController.thumbnails.filter { item in visible.contains(item.key) }
        let pending = visible.subtracting(switcherController.thumbnails.keys)
        captureTask?.cancel()
        captureTask = Task { @MainActor [weak self] in
            await withTaskGroup(of: (CGWindowID, CapturedWindowFrame?).self) { group in
                for id in pending {
                    group.addTask {
                        (id, try? await capture.captureWindow(id))
                    }
                }
                for await (id, frame) in group {
                    guard !Task.isCancelled else { break }
                    self?.switcherController.thumbnails[id] = frame
                }
            }
        }
    }

    func hideSwitcher() {
        captureTask?.cancel()
        switcherController.thumbnails.removeAll()
        switcherPanel?.dismiss(animated: false)
    }

    func presentZoneEditor(_ editState: ZoneEditState) {
        let baseModel = ZoneEditorModel(layout: editState.layout, referenceSize: editState.displayBounds.size)
        let editorModel = editState.selectedZoneIndices.sorted().reduce(baseModel) { model, index in
            model.togglingZoneSelection(index)
        }
        let box = zoneEditorBox ?? ZoneEditorBox(model: editorModel)
        box.model = editorModel
        zoneEditorBox = box
        let panel =
            zoneEditorPanel
            ?? SurfacePanel(archetype: .launcher) {
                ZoneEditorPanelContent(box: box, feedback: feedback)
            }
        zoneEditorPanel = panel
        panel.show(at: .center(displayID: editState.displayID))
    }

    func hideZoneEditor() {
        zoneEditorPanel?.dismiss(animated: false)
    }

    func presentFlashToast(
        title: String,
        subtitle: String?,
        displayID: UInt32?,
        duration: Duration,
    ) {
        flashDismissTask?.cancel()
        let content = FlashToastContent(title: title, subtitle: subtitle)
        let panel =
            flashPanel
            ?? SurfacePanel(archetype: .hud) {
                content
            }
        flashPanel = panel
        panel.updateContent(content)
        panel.show(at: .screenEdge(edge: .top, displayID: displayID))
        guard duration > .zero else { return }
        let activeClock = clock
        flashDismissTask = Task { @MainActor [weak self] in
            do {
                try await activeClock.sleep(for: duration)
            } catch {
                return
            }
            self?.flashPanel?.dismiss(animated: true)
        }
    }
}
