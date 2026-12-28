internal import AppKit
internal import Applications
internal import Foundation
internal import Interface
internal import Privacy
internal import PrivacyUI
internal import Processes
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct InspectorWindow: Scene {
    public init() {}

    public var body: some Scene {
        Window("Interface Inspector", id: "inspector") { InspectorView().frame(minWidth: 740, minHeight: 460) }.defaultSize(width: 1120, height: 700).commands {
            InspectorCommands()
            HierarchyCommands()
        }
    }
}

private struct InspectorView: View {
    @Environment(\.scenePhase) private var phase
    @State private var inspection = Inspection()
    @State private var treeQuery = ""
    @State private var showsDetails = false

    var body: some View {
        NavigationSplitView {
            ApplicationSidebar(inspection: inspection).navigationSplitViewColumnWidth(min: 190, ideal: 238, max: 340)
        } detail: {
            tree.inspector(isPresented: $showsDetails) { ElementDetails(inspection: inspection).inspectorColumnWidth(min: 300, ideal: 380, max: 540) }
        }.observeWindow(onEvent: inspection.windowChanged).task { await inspection.run() }.task(id: inspection.access) { [token = inspection.access] in await inspection.followAccess(token) }.task(
            id: inspection.tracking
        ) { [token = inspection.tracking] in await inspection.followFocus(token) }.task(id: inspection.selection) { [token = inspection.selection] in await inspection.followSelection(token) }.task(
            id: inspection.exitTarget
        ) { [target = inspection.exitTarget] in await inspection.followExit(target) }.task(id: inspection.highlight.id) { [token = inspection.highlight.id] in await inspection.updateHighlight(token) }
            .onDisappear(perform: inspection.close).onChange(of: phase) { _, phase in
                switch phase {
                case .active: inspection.foreground()
                default: inspection.endHover()
                }
            }.onChange(of: inspection.source) { _, _ in treeQuery = "" }.onChange(of: inspection.selection) { _, _ in showsDetails = inspection.selected != nil }.onReceive(
                NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didHideApplicationNotification), perform: inspection.applicationVisibilityChanged
            ).onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnhideApplicationNotification), perform: inspection.applicationVisibilityChanged).onReceive(
                NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            ) { _ in inspection.displayChanged() }
    }

    // --- [BROWSING]

    private var pickButton: some View {
        Button("Pick Under Pointer", systemImage: "cursorarrow.rays") {
            treeQuery = ""
            inspection.pick()
        }.disabled(!inspection.allowed || inspection.busy).help(
            inspection.pointerScope.map { _ in "Pick within the chosen app after three seconds" } ?? "Move the pointer over a control within three seconds")
    }

    @ViewBuilder private var tree: some View {
        switch (inspection.allowed, inspection.root) {
        case (false, _):
            ContentUnavailableView {
                Label("Accessibility Access", systemImage: "accessibility")
            } description: {
                switch inspection.application {
                case let application? where inspection.permission != .accessibility: Text("Allow access to \(application.displayName) to inspect its interface.")
                default: Text("Choose an app to request access to it, or allow access to all applications.")
                }
            } actions: {
                PermissionList([.init(inspection.permission, symbol: .system("accessibility"))])
                switch inspection.permission {
                case .accessibility: EmptyView()
                default: Button("Use All Applications", action: inspection.stop).keyboardShortcut(.cancelAction)
                }
            }
        case (_, .some):
            let unavailable = inspection.host == nil || !inspection.allowed
            VStack(spacing: 0) {
                HStack {
                    Button("Pick Focus", systemImage: "scope") {
                        treeQuery = ""
                        inspection.focus()
                    }.disabled(unavailable || inspection.busy).help("Select the focused element in the chosen app")
                    pickButton
                    Spacer()
                    Button("Copy Branch Metadata XML", systemImage: "doc.on.doc") { [token = inspection.selection] in inspection.copy(.branch, for: token) }.labelStyle(.iconOnly).disabled(
                        !inspection.canRead || inspection.busy
                    ).help("Copy two levels of descendants without labels or values")
                }.padding(.horizontal, 12).padding(.top, 10)
                HierarchyView(inspection: inspection, treeQuery: $treeQuery)
                status
            }.toolbar {
                ToolbarItemGroup {
                    Toggle("Follow Focus", systemImage: "viewfinder", isOn: $inspection.followsFocus).toggleStyle(.button).labelStyle(.titleAndIcon).disabled(
                        unavailable || inspection.busy && !inspection.followsFocus
                    ).help("Track the chosen app’s focus until you select a row or read its details")
                    Toggle("Highlight", systemImage: "rectangle.dashed", isOn: $inspection.highlights).toggleStyle(.button).labelStyle(.titleAndIcon).disabled(inspection.selected == nil).help(
                        "Show the selected element. Hover over a row for a preview while Follow Focus is off.")
                    Toggle("Details", systemImage: "sidebar.right", isOn: $showsDetails).toggleStyle(.button).labelStyle(.titleAndIcon).disabled(inspection.row == nil).help(
                        "Show or hide element details")
                }
            }
        case (_, nil):
            VStack(spacing: 0) {
                ContentUnavailableView {
                    Label("Inspect an Element", systemImage: "cursorarrow.rays")
                } description: {
                    Text("Choose an application in the sidebar or start a three-second countdown, then point to a control outside Inspector.")
                } actions: {
                    pickButton.buttonStyle(.borderedProminent)
                }
                status
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch (inspection.busy, inspection.notice) {
        case (true, _):
            HStack(spacing: 8) {
                switch inspection.pickInterval {
                case let interval?:
                    Label("Point to a control outside Inspector", systemImage: "cursorarrow.rays")
                    Text(timerInterval: interval).monospacedDigit().fixedSize().accessibilityHidden(true)
                case nil:
                    ProgressView().controlSize(.small)
                    Text("Reading accessibility data")
                }
                Spacer()
                Button("Cancel", action: inspection.cancelRequest).keyboardShortcut(.cancelAction).help("Cancel the current request (Esc)")
            }.inspectorStatus()
        case (false, .failure(let error)?): Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).inspectorStatus()
        case (false, .copied(let summary)?): Label(summary, systemImage: "checkmark").inspectorStatus()
        case (false, nil) where inspection.followsFocus: Label(inspection.focusIssue ?? "Following focus in the chosen app", systemImage: "viewfinder").inspectorStatus()
        case (false, nil): EmptyView()
        }
    }
}

private struct ApplicationSidebar: View {
    let inspection: Inspection
    @State private var query = ""
    @State private var showsBackground = false

    var body: some View {
        let applications = inspection.applications.filter { application in
            query.isEmpty || [application.displayName, application.bundleIdentifier ?? "", String(application.process.pid)].contains { $0.localizedStandardContains(query) }
        }
        let groups = Dictionary(grouping: applications, by: \.activationPolicy)
        let selection = Binding<ProcessInstance?>(get: { inspection.host }) { process in
            switch process {
            case inspection.host, nil: break
            case let process?: inspection.open(process)
            }
        }
        List(selection: selection) {
            groups[.regular].map { apps in Section("Applications") { rows(apps) } }
            groups[.accessory].map { apps in Section("Background Apps", isExpanded: $showsBackground) { rows(apps) } }
        }.listStyle(.sidebar).searchable(text: $query, placement: .sidebar, prompt: "Find an app").overlay {
            switch (query, applications.isEmpty) {
            case ("", _), (_, false): EmptyView()
            default: ContentUnavailableView.search(text: query)
            }
        }.onChange(of: query) { _, query in showsBackground = !query.isEmpty }.onChange(of: inspection.host) { _, host in
            switch host {
            case nil: query = ""
            case let host? where !applications.contains(where: { $0.process == host }): query = ""
            default: break
            }
        }.safeAreaInset(edge: .bottom, spacing: 0) { footer }
    }

    private func rows(_ applications: [RunningApplication]) -> some View {
        ForEach(applications, id: \.process) { application in
            HStack(spacing: 9) {
                switch application.icon {
                case let icon?: Image(nsImage: icon).resizable().scaledToFit().frame(width: 25, height: 25).accessibilityHidden(true)
                case nil: Image(systemName: "app").frame(width: 25, height: 25).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(application.displayName).lineLimit(1)
                    Text([application.bundleIdentifier, "PID \(application.process.pid)"].compactMap(\.self).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle)
                }
            }.padding(.vertical, 3).tag(application.process).help("\(application.displayName) · PID \(application.process.pid)").accessibilityElement(children: .combine).accessibilityAction {
                inspection.open(application.process)
            }
        }
    }

    private var footer: some View {
        let access =
            switch (inspection.unrestricted, inspection.allowed) {
            case (true, _): (label: "Accessibility Allowed", symbol: "checkmark.circle")
            case (false, true): (label: "Chosen App Allowed", symbol: "checkmark.circle")
            case (false, false): (label: "Accessibility Required", symbol: "exclamationmark.circle")
            }
        return HStack {
            Label(access.label, systemImage: access.symbol).labelStyle(.titleAndIcon).font(.caption).foregroundStyle(.secondary)
            Spacer()
            switch inspection.pointerScope {
            case .some where inspection.allowed: Button("Use All Applications", systemImage: "macwindow.on.rectangle", action: inspection.stop).help("Request access to all applications")
            default: EmptyView()
            }
            Button("Refresh Applications", systemImage: "arrow.clockwise", action: inspection.reloadApplications).help("Refresh running applications")
        }.buttonStyle(.borderless).labelStyle(.iconOnly).padding(12).background(.bar)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { fileprivate func inspectorStatus() -> some View { font(.caption).padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.6)) } }
