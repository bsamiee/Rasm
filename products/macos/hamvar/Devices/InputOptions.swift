internal import CoreGraphics
private import Files
internal import Foundation
private import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct InputOptions: View {
    private nonisolated struct Filter: Identifiable, Sendable {
        let id: pid_t
        let name: String
        let locations: String

        @concurrent static func overlapping() async throws(WindowServerError) -> [Self]? {
            try EventTap.overlapping(processID: ProcessInfo.processInfo.processIdentifier)?.map { pid, taps throws(WindowServerError) in
                let stages = Set(taps.map(\.tapPoint)).sorted { $0.rawValue < $1.rawValue }.map { String(localized: $0.title) }
                return try Self(id: pid, name: ServerConnection.processDisplayName(of: pid) ?? String(localized: "Process \(pid)"), locations: stages.formatted(.list(type: .and)))
            }.sorted(using: KeyPathComparator(\.name, comparator: .localizedStandard))
        }
    }

    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme
    @State private var filters: Result<[Filter]?, WindowServerError>?
    @State private var refresh = UUID()

    var body: some View {
        @Bindable var store = session.store
        PanelSection {
            otherWriters.modifier(theme.menu.row)
            Toggle("Unstick input", isOn: $store.input.unstick).help("Release held buttons and keys when a device stops reporting input").modifier(theme.menu.row)
            Button("Release held input now", systemImage: "keyboard.chevron.compact.down", action: session.input.unstick).buttonStyle(.menuRow(dismissesPanel: false)).help(
                "Stop recording and release held buttons and keys")
            Button("Events") { session.navigation.present(.events) }.buttonStyle(.menuRow(dismissesPanel: false, opensPage: true)).help("Show incoming events and the bindings they trigger")
        }
    }

    private var otherWriters: some View {
        let replaced = session.devices.all.filter { session.motion.readings[$0.id]?.wasReplaced == true }
        let processes = (filters?.success ?? nil) ?? []
        let (summary, detail): (Text, Text) =
            switch filters {
            case _ where !replaced.isEmpty: (Text(replaced.count, format: .number), Text("Another process changed these devices. Their settings were restored."))
            case .success(.some)? where processes.isEmpty: (Text("None found"), Text("No overlapping input filters"))
            case .success(.some)?: (Text("\(processes.count) possible"), Text("These processes can change the same input events."))
            case .success(nil)?: (Text("Unknown"), Text("No active input tap to compare"))
            case .failure(let error)?: (Text("Unavailable"), Text(verbatim: error.localizedDescription))
            case nil: (Text("Inspect"), Text("Inspect device setting changes and overlapping input filters"))
            }
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: theme.spacing.sm) {
                detail.foregroundStyle(.secondary)
                ForEach(replaced) { device in Text(verbatim: device.name) }
                ForEach(processes) { filter in LabeledContent(filter.name, value: filter.locations).help("Process \(filter.id)") }
                filters == nil ? ProgressView().controlSize(.small) : nil
                Button("Refresh", systemImage: "arrow.clockwise") { refresh = UUID() }
            }.textRole(.callout).padding(.bottom, theme.spacing.sm).task(id: refresh) {
                let result = await Result(catching: Filter.overlapping)
                filters = Task.isCancelled ? filters : result
            }
        } label: {
            LabeledContent {
                summary.monospacedDigit()
            } label: {
                Text("Other writers")
            }
        }.disclosureGroupStyle(.header(edge: .leading, heading: .body)).help(detail)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension CGEventTapLocation {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .cghidEventTap: "HID"
        case .cgSessionEventTap: "Session"
        case .cgAnnotatedSessionEventTap: "Annotated session"
        @unknown default: "Event tap"
        }
    }
}
