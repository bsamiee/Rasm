internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

struct DesktopCaptureCandidate<WindowID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    let id: WindowID
    let bundleID: String
    let title: String
    let frame: CGRect
    let display: Display
    var launchTarget: WorkspaceLaunchTarget?
    var isIncluded = true
    var zones: [Int] = []
    var documentURL: URL?
}

struct DesktopCaptureEditorModel<WindowID: Hashable & Sendable>: Equatable, Sendable {
    let opening = UUID()
    let snapshotID: WorkspaceLayoutSnapshot.ID
    let displays: [Display]
    var name: String
    var candidates: [DesktopCaptureCandidate<WindowID>]
    var selectedID: WindowID?
    fileprivate var launchDrafts: [WindowID: WorkspaceLaunchDraft] = [:]

    init(name: String, displays: [Display], windows: [DesktopCaptureCandidate<WindowID>], activeLayout: ZoneLayout? = nil, snapshotID: WorkspaceLayoutSnapshot.ID = .init(UUID())) {
        (self.snapshotID, self.displays, self.name, selectedID) = (snapshotID, displays, name, windows.first?.id)
        candidates = windows.map { window in
            var matched = window
            matched.zones =
                window.zones.isEmpty
                ? activeLayout?.resolved(in: window.display.usableBounds).selectZone(at: CGPoint(x: window.frame.midX, y: window.frame.midY)).map { index in [index] } ?? [] : window.zones
            return matched
        }
    }

    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && candidates.lazy.filter(\.isIncluded).allSatisfy { candidate in launchDrafts[candidate.id].map { $0.target != nil } ?? true }
    }

    var snapshot: WorkspaceLayoutSnapshot {
        let apps = candidates.filter(\.isIncluded).map { candidate in
            let target = launchDrafts[candidate.id]?.target ?? candidate.launchTarget
            let sameTarget = target == candidate.launchTarget
            return WorkspaceAppSnapshot(
                bundleID: candidate.bundleID, displayUUID: candidate.display.configuration.registeredUUID, normalizedFrame: candidate.frame.normalized(in: candidate.display.usableBounds),
                zoneIndices: candidate.zones, launchTarget: target, windowTitle: sameTarget && !candidate.title.isEmpty ? candidate.title : nil, documentURL: sameTarget ? candidate.documentURL : nil)
        }
        return WorkspaceLayoutSnapshot(id: snapshotID, name: name, displays: displays, apps: apps)
    }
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

    init(_ target: WorkspaceLaunchTarget?, defaultBundleID: String) {
        let input: (Kind, String, [String]) =
            switch target ?? .appBundle(bundleID: defaultBundleID) {
            case .appBundle(let bundleID): (.application, bundleID, [])
            case .file(let url): (.document, url.absoluteString, [])
            case .url(let url): (.url, url.absoluteString, [])
            case .executable(let url, let arguments): (.executable, url.absoluteString, arguments)
            }
        kind = input.0
        arguments = IdentifiedArray(uniqueElements: input.2.enumerated().map { offset, value in Argument(id: offset, value: value) })
        nextArgumentID = input.2.count
        values = [.application: defaultBundleID].merging([input.0: input.1]) { _, authored in authored }
    }

    var value: String {
        get { values[kind, default: ""] }
        set { values[kind] = newValue }
    }

    var target: WorkspaceLaunchTarget? {
        switch kind {
        case .application:
            let bundleID = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return bundleID.isEmpty || bundleID.contains(where: \.isWhitespace) ? nil : .appBundle(bundleID: bundleID)
        case .document: return file.map { file in .file(url: file) }
        case .url:
            let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines))
            return url.flatMap { url in url.scheme == nil || url.isFileURL ? nil : .url(url: url) }
        case .executable: return file.map { file in .executable(url: file, arguments: arguments.map(\.value)) }
        }
    }

    private var file: URL? { value.hasPrefix("/") ? URL(filePath: value) : URL(string: value).flatMap { url in url.isFileURL && url.path(percentEncoded: false).hasPrefix("/") ? url : nil } }

    mutating func choose(_ file: URL, for kind: Kind) { values[kind] = file.path(percentEncoded: false) }

    mutating func addArgument() {
        arguments.append(Argument(id: nextArgumentID, value: ""))
        nextArgumentID += 1
    }
}

struct DesktopCaptureEditorView<WindowID: Hashable & Sendable>: View {
    @Environment(\.theme) private var theme

    @Binding var model: DesktopCaptureEditorModel<WindowID>

    var maxVisibleCandidateRows = 4
    var maxVisibleArgumentRows = 3
    var argumentLineLimit: ClosedRange<Int> = 1...3

    var body: some View {
        let rowHeight = Typography.Role.body.defaultPointSize + theme.spacing.lg
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            TextField(LocalizedStringResource("Workspace Snapshot Name", bundle: .module), text: $model.name).textFieldStyle(.bordered)
            ViewThatFits(in: .horizontal) {
                previews
                ScrollView(.horizontal) { previews }
            }
            List($model.candidates, selection: $model.selectedID) { $candidate in
                HStack {
                    Toggle(candidate.title.isEmpty ? candidate.bundleID : candidate.title, isOn: $candidate.isIncluded)
                    Spacer()
                    Text(candidate.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(candidate.zones.map { zone in String(localized: "Zone \(zone + 1)", bundle: .module) }.formatted()).font(.caption2.monospacedDigit())
                }.tag(candidate.id)
            }.frame(minHeight: rowHeight, idealHeight: rowHeight * CGFloat(min(maxVisibleCandidateRows, max(1, model.candidates.count))))
            model.candidates.first(where: { $0.id == model.selectedID }).map { selected in
                WorkspaceLaunchTargetEditor(
                    draft: Binding {
                        model.launchDrafts[selected.id] ?? WorkspaceLaunchDraft(selected.launchTarget, defaultBundleID: selected.bundleID)
                    } set: { authored in
                        model.launchDrafts[selected.id] = authored
                    }, maxVisibleArgumentRows: maxVisibleArgumentRows, argumentLineLimit: argumentLineLimit
                ).id(selected.id)
            }
        }.padding(theme.spacing.contentPadding)
    }

    private var previews: some View {
        let included = Dictionary(grouping: model.candidates.filter(\.isIncluded), by: \.display.id)
        return HStack(spacing: theme.spacing.item) {
            ForEach(model.displays) { display in
                let windows = included[display.id, default: []].map { candidate in
                    WindowArrangementItem(id: candidate.id, title: candidate.title, frame: candidate.frame, isFocused: candidate.id == model.selectedID)
                }
                WindowArrangementPreview(displayFrame: display.usableBounds, windows: windows, selectedID: $model.selectedID)
            }
        }
    }
}

private struct WorkspaceLaunchTargetEditor: View {
    @Environment(\.theme) private var theme

    @Binding var draft: WorkspaceLaunchDraft
    let maxVisibleArgumentRows: Int
    let argumentLineLimit: ClosedRange<Int>

    @State private var chooser: WorkspaceLaunchDraft.Kind?
    @State private var fileErrors: [WorkspaceLaunchDraft.Kind: String] = [:]

    var body: some View {
        let traits = draft.kind.traits
        GroupBox(LocalizedStringResource("Launch Target", bundle: .module)) {
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                Picker(LocalizedStringResource("Kind", bundle: .module), selection: $draft.kind) {
                    ForEach(WorkspaceLaunchDraft.Kind.allCases, id: \.self) { kind in Text(kind.traits.title).tag(kind) }
                }
                HStack {
                    TextField(traits.field, text: $draft.value).textFieldStyle(.bordered)
                    switch draft.kind {
                    case .document, .executable: Button(LocalizedStringResource("Choose File…", bundle: .module)) { chooser = draft.kind }
                    case .application, .url: EmptyView()
                    }
                }
                switch draft.kind {
                case .application, .document, .url: EmptyView()
                case .executable:
                    draft.arguments.isEmpty
                        ? nil
                        : ScrollView {
                            VStack(spacing: theme.spacing.xs) {
                                ForEach(draft.arguments.enumerated(), id: \.element.id) { index, argument in
                                    HStack {
                                        let value = Binding {
                                            draft.arguments[id: argument.id]?.value ?? argument.value
                                        } set: { value in
                                            draft.arguments[id: argument.id]?.value = value
                                        }
                                        TextField(LocalizedStringResource("Argument \(index + 1)", bundle: .module), text: value, axis: .vertical).textFieldStyle(.bordered).lineLimit(
                                            argumentLineLimit)
                                        Button(role: .destructive) {
                                            draft.arguments.remove(id: argument.id)
                                        } label: {
                                            Label(LocalizedStringResource("Remove Argument \(index + 1)", bundle: .module), systemImage: "minus.circle")
                                        }.labelStyle(.iconOnly).help(Text("Remove Argument \(index + 1)", bundle: .module))
                                    }
                                }
                            }
                        }.frame(idealHeight: CGFloat(min(draft.arguments.count, maxVisibleArgumentRows)) * (Typography.Role.body.defaultPointSize + theme.spacing.lg))
                    Button(LocalizedStringResource("Add Argument", bundle: .module), systemImage: "plus") { draft.addArgument() }
                }
                Group {
                    fileErrors[draft.kind].map { message in Text(verbatim: message) }
                    draft.target == nil ? Text("Enter a valid \(Text(traits.field)) to save this launch target.", bundle: .module) : nil
                }.font(theme.typography.caption).foregroundStyle(.secondary)
            }
        }.fileImporter(isPresented: Binding(get: { chooser != nil && chooser == draft.kind }, set: { isShown in chooser = isShown ? chooser : nil }), allowedContentTypes: [.item]) {
            [kind = draft.kind] result in
            switch result {
            case .success(let file):
                fileErrors[kind] = nil
                draft.choose(file, for: kind)
            case .failure(let error): fileErrors[kind] = error.localizedDescription
            }
        }
    }
}
