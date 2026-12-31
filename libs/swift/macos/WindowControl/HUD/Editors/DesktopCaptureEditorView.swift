public import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
public import Interface
internal import MemberwiseInit
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct DesktopCaptureEditorMetrics: Equatable, Sendable {
    public var maxVisibleCandidateRows = 4
    public var maxVisibleArgumentRows = 3
    public var argumentLineLimit: ClosedRange<Int> = 1...3
    public var minimumTileEdge: CGFloat? = nil
    public var hoverDwell: HoverDwell = .immediate
}

@MemberwiseInit(.internal, optionalsDefaultNil: true) struct DesktopCaptureCandidate<WindowID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    let id: WindowID
    let bundleID: String
    let title: String
    let frame: CGRect
    let display: Display
    var launchTarget: WorkspaceLaunchTarget?
    var isIncluded = true
    var zones: [Int] = []
    var documentURL: URL?
    var instance: UUID?
    var isMinimized = false
    @Init(.ignore) fileprivate var draft: WorkspaceLaunchDraft? = nil

    var displayTitle: String { title.isEmpty ? bundleID : title }

    fileprivate var snapshot: WorkspaceAppSnapshot {
        let target = draft?.target ?? launchTarget
        let unchanged = target == launchTarget
        return WorkspaceAppSnapshot(
            bundleID: bundleID, displayUUID: display.configuration.registeredUUID, normalizedFrame: frame.normalized(in: display.usableBounds), zoneIndices: zones, launchTarget: target,
            windowTitle: unchanged && !title.isEmpty ? title : nil, documentURL: unchanged ? documentURL : nil)
    }
}

struct DesktopCaptureEditorModel<WindowID: Hashable & Sendable>: Equatable, Sendable {
    let opening = UUID()
    let snapshotID: WorkspaceLayoutSnapshot.ID
    let displays: [Display]
    var name: String
    var candidates: IdentifiedArrayOf<DesktopCaptureCandidate<WindowID>>
    var selectedID: WindowID?

    init(
        name: String, displays: [Display], windows: [DesktopCaptureCandidate<WindowID>], activeLayout: ZoneLayout? = nil, activeDisplay: Display? = nil,
        snapshotID: WorkspaceLayoutSnapshot.ID = .init(UUID())
    ) {
        (self.snapshotID, self.displays, self.name, selectedID) = (snapshotID, displays, name, windows.first?.id)
        let display = activeDisplay ?? (displays.count == 1 ? displays.first : nil)
        let resolved = display.flatMap { display in activeLayout?.resolved(in: display.usableBounds) }
        candidates = IdentifiedArray(
            windows.lazy.map { window in
                var matched = window
                let zones = window.zones.isEmpty && window.display == display ? resolved : nil
                matched.zones = zones?.selectZone(at: CGPoint(x: window.frame.midX, y: window.frame.midY)).map { index in [index] } ?? window.zones
                return matched
            }, uniquingIDsWith: { _, latest in latest })
    }

    var selected: DesktopCaptureCandidate<WindowID>? { selectedID.flatMap { id in candidates[id: id] } }

    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && candidates.allSatisfy { candidate in !candidate.isIncluded || (candidate.draft.map { $0.target != nil } ?? true) }
    }

    var snapshot: WorkspaceLayoutSnapshot { WorkspaceLayoutSnapshot(id: snapshotID, name: name, displays: displays, apps: candidates.lazy.filter(\.isIncluded).map(\.snapshot)) }
}

private struct WorkspaceLaunchDraft: Equatable, Sendable {
    enum Kind: CaseIterable, Sendable {
        case application
        case document
        case url
        case executable

        var traits: (title: LocalizedStringResource, field: LocalizedStringResource) {
            switch self {
            case .application: (LocalizedStringResource("Application", bundle: .module), LocalizedStringResource("Bundle Identifier", bundle: .module))
            case .document: (LocalizedStringResource("Document", bundle: .module), LocalizedStringResource("File Path", bundle: .module))
            case .url: (LocalizedStringResource("URL", bundle: .module), LocalizedStringResource("URL", bundle: .module))
            case .executable: (LocalizedStringResource("Executable", bundle: .module), LocalizedStringResource("Executable Path", bundle: .module))
            }
        }
    }

    struct Argument: Identifiable, Equatable, Sendable {
        let id: Int
        var value: String
    }

    var kind: Kind
    var arguments: IdentifiedArrayOf<Argument>
    private var nextArgumentID: Int
    private var values: [Kind: String]
    var fileErrors: [Kind: String] = [:]

    init(_ target: WorkspaceLaunchTarget?, defaultBundleID: String) {
        let input: (kind: Kind, value: String, arguments: [String]) =
            switch target ?? .appBundle(bundleID: defaultBundleID) {
            case .appBundle(let bundleID): (.application, bundleID, [])
            case .file(let url): (.document, url.absoluteString, [])
            case .url(let url): (.url, url.absoluteString, [])
            case .executable(let url, let arguments): (.executable, url.absoluteString, arguments)
            }
        kind = input.kind
        arguments = IdentifiedArray(uniqueElements: input.arguments.enumerated().map { index, value in Argument(id: index, value: value) })
        nextArgumentID = input.arguments.count
        values = [.application: defaultBundleID]
        values[kind] = input.value
    }

    var value: String {
        get { values[kind, default: ""] }
        set { (values[kind], fileErrors[kind]) = (newValue, nil) }
    }

    mutating func addArgument() {
        arguments.append(Argument(id: nextArgumentID, value: ""))
        nextArgumentID += 1
    }

    var target: WorkspaceLaunchTarget? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        func file() -> URL? { text.hasPrefix("/") ? URL(filePath: text) : URL(string: text).flatMap { url in url.isFileURL && url.path(percentEncoded: false).hasPrefix("/") ? url : nil } }
        return switch kind {
        case .application: text.isEmpty || text.contains(where: \.isWhitespace) ? nil : .appBundle(bundleID: text)
        case .document: file().map(WorkspaceLaunchTarget.file)
        case .url: URL(string: text).flatMap { url in url.scheme == nil || url.isFileURL ? nil : .url(url: url) }
        case .executable: file().map { file in .executable(url: file, arguments: arguments.map(\.value)) }
        }
    }
}

struct DesktopCaptureEditorView<WindowID: Hashable & Sendable>: View {
    @Environment(\.theme) private var theme
    @Environment(\.fontResolutionContext) private var fontResolutionContext
    @Binding var model: DesktopCaptureEditorModel<WindowID>
    var metrics = DesktopCaptureEditorMetrics()

    var body: some View {
        let rowHeight = theme.typography.body.resolve(in: fontResolutionContext).pointSize + theme.spacing.lg
        let opening = model.opening
        let selection = model.selectedID
        let included = Dictionary(grouping: model.candidates.lazy.filter(\.isIncluded), by: \.display.id)
        let previews = HStack(spacing: theme.spacing.item) {
            ForEach(model.displays) { display in
                let windows = included[display.id, default: []].lazy.map { candidate in
                    WindowArrangementItem(id: candidate.id, title: candidate.displayTitle, frame: candidate.frame, isFocused: candidate.id == selection, isMinimized: candidate.isMinimized)
                }
                WindowArrangementPreview(displayFrame: display.usableBounds, windows: windows, selectedID: $model.selectedID, minimumTileEdge: metrics.minimumTileEdge, hoverDwell: metrics.hoverDwell)
            }
        }
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            TextField(LocalizedStringResource("Workspace Snapshot Name", bundle: .module), text: $model.name).textFieldStyle(.bordered)
            ViewThatFits(in: .horizontal) {
                previews
                ScrollView(.horizontal) { previews }
            }
            List($model.candidates, selection: $model.selectedID) { $candidate in
                HStack {
                    Toggle(candidate.displayTitle, isOn: $candidate.isIncluded)
                    Spacer()
                    Text(candidate.bundleID).font(theme.typography.caption.monospaced()).foregroundStyle(.secondary)
                    Text(candidate.zones.map { zone in String(localized: "Zone \(zone + 1)", bundle: .module) }.formatted()).font(theme.typography.caption2.monospacedDigit())
                }.tag(candidate.id)
            }.rows(model.candidates.count, atMost: metrics.maxVisibleCandidateRows, height: rowHeight)
            model.selected.map { selected in
                WorkspaceLaunchTargetEditor(
                    draft: Binding {
                        model.candidates[id: selected.id]?.draft ?? WorkspaceLaunchDraft(selected.launchTarget, defaultBundleID: selected.bundleID)
                    } set: { authored in
                        let current = model.opening == opening && model.selectedID == selected.id && model.selected?.instance == selected.instance
                        (current ? selected.id : nil).map { id in model.candidates[id: id]?.draft = authored }
                    }, metrics: metrics, rowHeight: rowHeight
                ).id(selected.id).id(selected.instance)
            }
        }.padding(theme.spacing.contentPadding)
    }
}

private struct WorkspaceLaunchTargetEditor: View {
    @Environment(\.theme) private var theme

    @Binding var draft: WorkspaceLaunchDraft
    let metrics: DesktopCaptureEditorMetrics
    let rowHeight: CGFloat

    @State private var chooser: (id: UUID, kind: WorkspaceLaunchDraft.Kind)?
    @State private var isChoosing = false

    var body: some View {
        let kind = draft.kind
        let traits = kind.traits
        let request = chooser
        let dismiss = { (chooser, isChoosing) = (nil, false) }
        GroupBox(LocalizedStringResource("Launch Target", bundle: .module)) {
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                Picker(LocalizedStringResource("Kind", bundle: .module), selection: $draft.kind) {
                    ForEach(WorkspaceLaunchDraft.Kind.allCases, id: \.self) { kind in Text(kind.traits.title).tag(kind) }
                }
                HStack {
                    TextField(traits.field, text: $draft.value).textFieldStyle(.bordered)
                    switch kind {
                    case .document, .executable: Button(LocalizedStringResource("Choose File…", bundle: .module)) { (chooser, isChoosing) = ((UUID(), kind), true) }
                    case .application, .url: EmptyView()
                    }
                }
                switch kind {
                case .application, .document, .url: EmptyView()
                case .executable:
                    draft.arguments.isEmpty
                        ? nil
                        : ScrollView {
                            VStack(spacing: theme.spacing.xs) {
                                ForEach($draft.arguments) { $argument in
                                    let index = draft.arguments.index(id: argument.id) ?? draft.arguments.endIndex
                                    HStack {
                                        TextField(LocalizedStringResource("Argument \(index + 1)", bundle: .module), text: $argument.value, axis: .vertical).textFieldStyle(.bordered).lineLimit(
                                            metrics.argumentLineLimit.clamped(to: 1...Int.max))
                                        let remove = LocalizedStringResource("Remove Argument \(index + 1)", bundle: .module)
                                        Button(remove, systemImage: "minus.circle", role: .destructive) { draft.arguments.remove(id: argument.id) }.labelStyle(.iconOnly).help(Text(remove))
                                    }
                                }
                            }
                        }.rows(draft.arguments.count, atMost: metrics.maxVisibleArgumentRows, height: rowHeight)
                    Button(LocalizedStringResource("Add Argument", bundle: .module), systemImage: "plus") { draft.addArgument() }
                }
                Group {
                    draft.fileErrors[kind].map { message in Text(verbatim: message) }
                    draft.target == nil ? Text("Enter a valid \(Text(traits.field)) to save this launch target.", bundle: .module) : nil
                }.font(theme.typography.caption).foregroundStyle(.secondary)
            }
        }.fileImporter(isPresented: $isChoosing, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            (request?.id == chooser?.id && request?.kind == draft.kind ? request : nil).map { request in
                chooser = nil
                let choice: (value: String, error: String?) =
                    switch result {
                    case .success(let files): (files.first?.absoluteString ?? draft.value, nil)
                    case .failure(let error): (draft.value, error.localizedDescription)
                    }
                (draft.value, draft.fileErrors[request.kind]) = choice
            }
        } onCancellation: {
            chooser = request?.id == chooser?.id ? nil : chooser
        }.onChange(of: kind, dismiss).onDisappear(perform: dismiss)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    fileprivate func rows(_ count: Int, atMost limit: Int, height: CGFloat) -> some View {
        let maximum = height * CGFloat(max(1, min(count, limit)))
        return frame(minHeight: height, idealHeight: maximum, maxHeight: maximum)
    }
}
