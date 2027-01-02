private import AppKit
private import Applications
internal import Encoding
internal import Files
internal import Foundation
internal import InputMapping
private import Interface
internal import Keyboard
internal import SwiftUI
private import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct MappingProfiles: Codable, Equatable, Sendable {
    struct Entry: Identifiable, Codable, Equatable, Sendable {
        var id = UUID()
        let name: String
        let options: MappingDocument.Profile.Options
        var layout: KeyboardReport.StandardType?
        var snapshot: JSONDocument<RuleSnapshot<ActionValue>>?
    }

    var source: Data
    let machineIdentifier: String
    let format: MappingDocument.Format
    let global: MappingDocument.Global
    let machines: [String: MappingDocument.Machine]
    var entries: [Entry]
    var selected: Int?

    var machine: MappingDocument.Machine? { machines[machineIdentifier] }
    var current: Entry? { selected.flatMap { entries.indices.contains($0) ? entries[$0] : nil } }

    func installing(_ asset: MappingDocument, rules: Set<UUID>) throws(MappingRefusal) -> Self {
        switch format {
        case .javascript: return self
        case .json:
            let base = try MappingDocument(source)
            let target = try selected.map { index throws(MappingRefusal) in try base.editing(.select(index)) } ?? base
            var updated = self
            updated.source = try target.installing(asset, rules: rules).source
            return updated
        }
    }
}

struct MappingImport: View {
    private nonisolated struct Review: Sendable {
        let source: URL
        let profiles: MappingProfiles
        let document: MappingDocument
        let original: Preferences
        let destination: URL?

        var appends: Bool {
            switch document.kind {
            case .configuration: false
            case .asset, .rule: true
            }
        }

        @concurrent static func read(_ source: URL, original: Preferences, destination: URL?) async throws(MappingRefusal) -> Self {
            let document = source.isFileURL ? try MappingDocument.read(.init(source)) : try await MappingDocument.fetch(source)
            let entries = document.profiles.map { profile in
                MappingProfiles.Entry(name: profile.name, options: profile.options, layout: profile.options.keyboard, snapshot: JSONDocument(profile.projecting(ActionValue.init)))
            }
            let profiles = MappingProfiles(
                source: document.source, machineIdentifier: MappingDocument.machineIdentifier(), format: document.format, global: document.global, machines: document.machines, entries: entries,
                selected: document.profiles.firstIndex(where: \.selected))
            return Self(source: source, profiles: profiles, document: document, original: original, destination: destination)
        }

        @concurrent func installing(_ chosen: Set<UUID>) async throws(MappingRefusal) -> Preferences {
            var next = original
            next.imported = try original.imported?.installing(document, rules: chosen)
            let rules = document.current?.projecting(ActionValue.init).rules ?? []
            let additions = rules.filter { chosen.contains($0.id) }.map { rule in
                var enabled = rule
                enabled.enabled = true
                return enabled
            }
            next.snapshot.rules.insert(contentsOf: additions, at: 0)
            return next
        }

        @concurrent static func sources(_ standard: DocumentReference) async throws(any Error) -> (DocumentReference?, [DocumentReference]) {
            try (standard.url.status().map { _ in standard }, MappingDocument.userRevisions())
        }
    }

    var source: URL?
    var onClose: (() -> Void)?
    @Environment(Session.self) private var session
    @Environment(\.locale) private var locale
    @State private var suggested: DocumentReference?
    @State private var revisions: [DocumentReference] = []
    @State private var review: Review?
    @State private var pending: URL?
    @State private var index = 0
    @State private var chosen: Set<UUID> = []
    @State private var failure: String?
    @State private var run = ActionRun()

    var body: some View {
        let standard = MappingDocument.userConfiguration()
        PanelSection("Karabiner-Elements") {
            session.store.imported.map { MappingProfileMenu(profiles: $0) }
            suggested.map { source in AsyncActionButton("Review existing configuration", run: run, onFailure: report) { try await load(source.url) }.help(source.url.path(percentEncoded: false)) }
            if let editor = session.store.imported?.machine?.editor, let suggested {
                AsyncActionButton("Open in external editor", run: run, onFailure: report) { _ = try await Installation(at: editor).open(documents: [suggested.url]) }
            }
            revisions.first.map { _ in
                Menu("Dated revisions") { ForEach(revisions) { revision in AsyncActionButton("\(revision.name)", run: run, onFailure: report) { try await load(revision.url) } } }
            }
            AsyncActionButton("Choose configuration…", run: run, onFailure: report) {
                let url = try await NSOpenPanel().selectURL(for: standard.url, allowing: [.json, .javaScript], level: .statusBar, locale: locale)
                try await load(url)
            }
            failure.map { Text(verbatim: $0).foregroundStyle(.theme(.destructive)).textSelection(.enabled) }
            review.map(preview)
        }.task(id: source) {
            do {
                switch source {
                case let url?: try await load(url)
                case nil: (suggested, revisions) = try await Review.sources(standard)
                }
            } catch { report(error) }
        }
    }

    private func report(_ error: any Error) { failure = error.localizedDescription }

    private func load(_ source: URL) async throws(any Error) {
        (review, failure, pending) = (nil, nil, source)
        let next = try await Review.read(source, original: session.store.value, destination: session.store.url)
        try Task.checkCancellation()
        try CancellationError.require(pending == source, .cancelled)
        chosen = Set(next.document.current?.snapshot.rules.map(\.id) ?? [])
        (index, review) = (next.profiles.selected ?? 0, next)
    }

    @ViewBuilder private func preview(_ candidate: Review) -> some View {
        let entries = candidate.profiles.entries
        Text(verbatim: candidate.source.formatted()).textSelection(.enabled)
        Picker("Profile", selection: $index) { ForEach(entries.enumerated(), id: \.element.id) { offset, entry in Text(verbatim: entry.name).tag(offset) } }
        let snapshot = entries[index].snapshot?.known
        let rules = snapshot?.rules ?? []
        switch candidate.document.kind {
        case .configuration:
            let timing = candidate.document.profiles[index].snapshot.timing
            DisclosureGroup {
                ForEach(BindingTiming.Threshold.allCases, id: \.self) { threshold in
                    LabeledContent {
                        Text(timing[threshold: threshold], format: .number)
                    } label: {
                        Text(threshold.title)
                    }
                }
            } label: {
                Text("Timing")
            }
            entries[index].layout.map { layout in
                LabeledContent {
                    Text(layout.title)
                } label: {
                    Text("Keyboard layout")
                }
            }
            Text("\(entries[index].options.devices.count) device settings")
        case .asset(let title, _): Text(verbatim: title)
        case .rule: Text("Rule")
        }
        Text("\(rules.count) rules and \(rules.flatMap(\.bindings).count) bindings")
        ForEach(rules) { rule in
            DisclosureGroup {
                rule.notes.map { Text(verbatim: $0) }
                ForEach(rule.bindings) { binding in
                    LabeledContent(binding.title, value: binding.disposition.title).disabled(!binding.enabled)
                    ForEach(binding.outputs) { output in
                        LabeledContent {
                            Text(session.title(for: output.action))
                        } label: {
                            Text(verbatim: output.phase.title)
                        }
                    }
                }
            } label: {
                switch candidate.document.kind {
                case .configuration: Text(verbatim: rule.name).disabled(!rule.enabled)
                case .asset, .rule: Toggle(isOn: $chosen[contains: rule.id]) { Text(verbatim: rule.name) }
                }
            }
        }
        DisclosureGroup {
            Text(verbatim: String(decoding: candidate.profiles.source, as: UTF8.self)).font(.body.monospaced()).textSelection(.enabled)
        } label: {
            Text("Source document")
        }
        ForEach(candidate.document.refusals.enumerated(), id: \.offset) { _, refusal in Text(verbatim: refusal.message).foregroundStyle(.theme(.destructive)).textSelection(.enabled) }
        candidate.appends
            ? Text("Add these rules to the current configuration. You can undo this change.")
            : Text("Replace bindings, timing and imported profiles. Apply the selected profile’s keyboard and device settings. You can undo this change.")
        HStack {
            Button("Cancel", action: close)
            AsyncActionButton("Import", run: run, onSuccess: close, onFailure: report) {
                let store = session.store
                try CommandError.require(store.url == candidate.destination && store.value == candidate.original, .changed)
                switch candidate.document.kind {
                case .configuration: try await store.selectMapping(index, from: candidate.profiles, importing: true)
                case .asset, .rule:
                    let next = try await candidate.installing(chosen)
                    try CommandError.require(store.url == candidate.destination && store.value == candidate.original, .changed)
                    try await store.commitMapping(next)
                }
            }.disabled(!candidate.document.refusals.isEmpty || candidate.appends && chosen.isEmpty)
        }
    }

    private func close() {
        (review, pending) = (nil, nil)
        onClose?()
    }
}

struct MappingProfileMenu: View {
    let profiles: MappingProfiles
    @Environment(Session.self) private var session
    @State private var run = ActionRun()

    var body: some View {
        Menu {
            ForEach(profiles.entries.enumerated(), id: \.element.id) { index, entry in
                AsyncActionButton(run: run, onFailure: session.report, action: { try await session.store.selectMapping(index, from: profiles) }, label: { Text(verbatim: entry.name) }).disabled(
                    profiles.selected == index)
            }
        } label: {
            profiles.current.map { Text(verbatim: $0.name) } ?? Text("Profile")
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DocumentModel<Preferences> {
    func selectMapping(_ index: Int, from profiles: MappingProfiles, importing: Bool = false) async throws(CommandError) {
        try CommandError.require(profiles.entries.indices.contains(index), .parameters)
        let original = value
        try CommandError.require(importing || original.imported == profiles, .unavailable)
        var next = original
        var collection = profiles
        let previous = importing ? nil : profiles.selected
        try CommandError.require(previous.map(profiles.entries.indices.contains) != false, .parameters)
        switch previous {
        case let previous? where previous == index: return
        case let previous?:
            collection.entries[previous].snapshot = original.$snapshot
            collection.entries[previous].layout = original.keyboard.layout
        case nil: collection.selected = nil
        }
        next.$snapshot = try CommandError.require(collection.entries[index].snapshot.take(), or: .unavailable)
        next.keyboard.layout = collection.entries[index].layout ?? original.keyboard.layout
        collection.selected = index
        next.imported = collection
        try await commitMapping(next)
    }

    fileprivate func commitMapping(_ next: Preferences) async throws(CommandError) {
        let (original, target) = (value, url)
        let outcome = await Result { () async throws(FileError) in try await save { $0 == original && self.url == target ? next : nil } }
        let committed = try outcome.mapError(CommandError.failed).get()
        try CommandError.require(committed || value == next, .unavailable)
    }
}

extension Session {
    func openConfiguration(_ url: URL) async throws(any Error) {
        switch (url as NSURL).filePathURL {
        case nil: navigation.present(.mapping(try MappingDocument.location(for: url)))
        case let file?:
            let contents = await Result { () async throws(FileError) in try await store.contents(of: file) }
            switch contents {
            case .success: try await store.open(file)
            case .failure: navigation.present(.mapping(file))
            }
        }
    }
}
