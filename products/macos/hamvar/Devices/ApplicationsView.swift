internal import Algorithms
internal import AppKit
internal import Applications
internal import Files
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

struct ApplicationsView: View {
    @Environment(Session.self) private var session

    var bundleID: String?

    var body: some View {
        let preferences = session.store.preferences
        let ring = preferences.macros.ring
        let references = preferences.bindings.rules.flatMap { rule in
            let group = rule.condition.applications
            return rule.rows.flatMap { row in
                let identifiers = group.union(row.condition.applications).union(row.outputs.lazy.flatMap(\.condition.applications))
                return identifiers.compactMap { id in !id.isEmpty && (bundleID == nil || bundleID == id) ? (id, row) : nil }
            }
        }
        if let bundleID {
            let overrides = ring.overrides[bundleID, default: [:]]
            let slots = ring.resolved(for: bundleID).filter { overrides[$0.id] != nil }
            PointerView(scope: .application(bundleID))
            if !preferences.profiles.settings(in: .application(bundleID)).titles.isEmpty {
                PanelSection {
                    Button("Use inherited pointer values", systemImage: "arrow.uturn.backward") { session.store.preferences.profiles.remove(application: bundleID) }.buttonStyle(
                        .menuRow(dismissesPanel: false))
                }
            }
            PanelSection("Bindings") {
                ForEach(references.map(\.1)) { row in
                    Button {
                        let outputs = row.outputs
                        let match = outputs.first { $0.condition.applications.contains(bundleID) } ?? outputs.first
                        session.open(.row(row.id, match?.phase ?? .pressed, output: match?.id))
                    } label: {
                        Label(row.title, systemImage: row.trigger.symbol)
                    }.buttonStyle(.menuRow(dismissesPanel: false))
                }
                TriggerMenu { trigger in
                    switch session.store.preferences.bindings.add(trigger, in: bundleID) {
                    case let id?: session.open(.row(id, .pressed))
                    case nil: session.report("The application rule was removed.")
                    }
                } label: {
                    Label("Add binding", systemImage: "plus")
                }.panelRow()
            }
            PanelSection("Radial Menu") {
                ForEach(slots) { slot in
                    Button {
                        session.open(.slot(bundleID, slot.id))
                    } label: {
                        Label(session.title(for: slot.content), systemImage: slot.content.symbol)
                    }.buttonStyle(.menuRow(dismissesPanel: false)).contextMenu { Button("Use inherited slot") { session.store.preferences.macros.ring.assign(nil, to: slot.id, in: bundleID) } }
                }
                Button("Edit radial menu", systemImage: "circle.grid.2x2") {
                    session.actions.application = bundleID
                    session.actions.selectedSlot = nil
                    session.navigation.present(.ring)
                }.buttonStyle(.menuRow(dismissesPanel: false))
            }
        } else {
            let values = preferences.profiles.applications.mapValues(\.titles).filter { !$0.value.isEmpty }
            let bindings = references.grouped(by: \.0).mapValues { $0.map { $0.1.title } }
            let commands: [String: [String]] = ring.overrides.compactMapValues { overrides in
                let titles = ring.slots.compactMap { overrides[$0.id] }.map { session.title(for: $0) }
                return titles.isEmpty ? nil : titles
            }
            let apps = Set(values.keys).union(bindings.keys).union(commands.keys)
            PanelSection {
                ForEach(apps.sorted(), id: \.self) { identifier in
                    let titles = values[identifier, default: []] + bindings[identifier, default: []] + commands[identifier, default: []]
                    OverrideRow(destination: .application(identifier), titles: titles) { ApplicationLabel(bundleID: identifier) }
                }
                ApplicationPicker(selection: Binding(get: { nil }, set: { session.navigation.show($0.map(Navigation.Page.application) ?? .applications) })).panelRow()
            }
        }
    }
}

struct ApplicationPicker: View {
    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme
    @Binding var selection: String?
    @State private var choosing = false
    @State private var importing = false
    @State private var file: URL?
    @State private var catalog: (apps: [Identified<String, Installation>], issue: ApplicationError?)?

    var body: some View {
        Button {
            choosing = true
        } label: {
            if let selection { ApplicationLabel(bundleID: selection) } else { Label("Application", systemImage: "plus") }
        }.disabled(file != nil).popover(isPresented: $choosing) {
            VStack(alignment: .leading, spacing: theme.spacing.md) {
                if let catalog {
                    let selected = Binding(
                        get: { selection },
                        set: { id in
                            choosing = false
                            selection = id
                        })
                    SearchPicker("Application", catalog.apps, selection: selected) { item in
                        PickerOption(item.value.name, keywords: [item.id], icon: .file(item.value.url)) { label in label.help(item.id) }
                    }.searchPickerStyle(.inline())
                    if let issue = catalog.issue { Text("Some applications could not be read").textRole(.caption).foregroundStyle(.secondary).help(issue.localizedDescription) }
                } else {
                    ProgressView("Finding applications…").controlSize(.small)
                }
                Divider()
                Button("Choose Application…") { (choosing, importing) = (false, true) }
            }.frame(width: theme.panels.popoverIdealWidth).padding(theme.spacing.contentPadding).task {
                var listings = Installation.search().makeAsyncIterator()
                while let listing = await listings.next(isolation: #isolation), !Task.isCancelled {
                    let apps = listing.installations.lazy.filter { $0.activationPolicy == .regular }.uniqued(on: \.identifier).sorted(using: KeyPathComparator(\.name, comparator: .localizedStandard))
                    catalog = (apps.map { Identified($0, id: \.identifier) }, listing.unreadable.first?.failure)
                }
            }.onDisappear { catalog = nil }
        }.fileImporter(isPresented: $importing, allowedContentTypes: [.applicationBundle]) { result in
            do { file = try result.get() } catch CocoaError.userCancelled { return } catch { session.report(error) }
        }.task(id: file) {
            switch file {
            case nil: break
            case let url?:
                defer { file = nil }
                do {
                    let app = try await [url].withSecurityScope { () async throws(ApplicationError) in try await Installation.read(at: url) }
                    try Task.checkCancellation()
                    selection = app.identifier
                } catch is CancellationError, ApplicationError.cancelled { return } catch { session.report(error) }
            }
        }
    }
}

struct ApplicationLabel: View {
    let bundleID: String
    @State private var lookup: Result<Installation?, ApplicationError>?

    var body: some View {
        let (app, hint): (Installation?, String) =
            switch lookup {
            case .success(let match?)? where match.identifier == bundleID: (match, bundleID)
            case .failure(let error)?: (nil, error.localizedDescription)
            default: (nil, bundleID)
            }
        Label {
            Text(app?.name ?? bundleID).lineLimit(1).help(hint)
        } icon: {
            Glyph(app.map { .file($0.url) } ?? .system("app"))
        }.task(id: bundleID) {
            let result = await Result { () async throws(ApplicationError) in try await Installation.read(bundleIdentifier: bundleID) }
            lookup = Task.isCancelled ? lookup : result
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension BindingSettings {
    fileprivate mutating func add(_ trigger: InputTrigger, in bundleID: String) -> UUID? {
        let condition = InputCondition.application(bundleID)
        let row = InputBinding<ActionValue>(trigger: trigger)
        switch rules.first(where: { $0.enabled && $0.condition == condition }) {
        case let rule?: return add(row, to: rule.id)
        case nil:
            rules.append(InputRule(name: bundleID, condition: condition, rows: [row]))
            return row.id
        }
    }
}
