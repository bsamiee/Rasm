internal import AccessibilityControl
internal import AppKit
internal import Applications
internal import Foundation
internal import Interface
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
    @State private var applicationQuery = ""
    @State private var treeQuery = ""
    @State private var showsDetails = true

    private var applications: [RunningApplication] {
        inspection.applications.filter { application in
            applicationQuery.isEmpty
                || [application.displayName, application.bundleIdentifier ?? "", String(application.process.pid)].contains { field in field.localizedStandardContains(applicationQuery) }
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 190, ideal: 238, max: 340)
        } detail: {
            tree.inspector(isPresented: $showsDetails) { ElementDetails(inspection: inspection).inspectorColumnWidth(min: 280, ideal: 346, max: 520) }
        }.toolbar {
            ToolbarItemGroup {
                let unavailable = inspection.host == nil || !inspection.allowed
                Button("Application Root", systemImage: "macwindow") { inspection.open(inspection.host) }.disabled(unavailable || inspection.busy).help("Return to the chosen application's hierarchy")
                Button("Pick Focus", systemImage: "scope") {
                    treeQuery = ""
                    inspection.focus()
                }.disabled(unavailable || inspection.busy).help("Select the focused element in the chosen app")
                Toggle(isOn: $inspection.followsFocus) { Label("Follow Focus", systemImage: "viewfinder") }.toggleStyle(.button).disabled(unavailable || inspection.busy && !inspection.followsFocus)
                    .help("Follow the chosen app’s focus until you read an element’s details")
                Button("Pick Pointer", systemImage: "cursorarrow.rays") {
                    treeQuery = ""
                    inspection.pick()
                }.disabled(!inspection.allowed || inspection.busy).help("Sample the element under the pointer after three seconds")
                Toggle(isOn: $inspection.highlights) { Label("Highlight", systemImage: "rectangle.dashed") }.toggleStyle(.button).disabled(inspection.selected == nil).help(
                    "Show the selected element on screen")
                Button("Copy Branch Metadata XML", systemImage: "doc.on.doc", action: inspection.copyBranchXML).disabled(!inspection.canRead || inspection.busy).help(
                    "Read two levels of descendants and copy structural XML without labels or values")
                Button("Details", systemImage: "sidebar.right") { showsDetails.toggle() }.help("Show or hide element details")
            }
        }.task { await inspection.run() }.task(id: inspection.followedProcess) { [process = inspection.followedProcess] in await inspection.followFocus(process) }.task(id: inspection.selection) {
            [token = inspection.selection] in await inspection.followSelection(token)
        }.task(id: inspection.exitTarget) {
            [target = inspection.exitTarget] in await inspection.followExit(target)
        }.task(id: inspection.highlightID) { [token = inspection.highlightID] in await inspection.updateHighlight(token) }.onDisappear(perform: inspection.close).onChange(of: phase) { _, phase in
            switch phase {
            case .active:
                inspection.accessChanged()
                inspection.reloadApplications()
            default: break
            }
        }.onChange(of: inspection.source) { _, _ in treeQuery = "" }.onChange(of: inspection.followedProcess) { _, _ in treeQuery = "" }.onChange(of: inspection.highlights) { _, _ in
            inspection.visibilityChanged()
        }.onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in inspection.displayChanged() }.onReceive(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
        ) { _ in inspection.displayChanged() }.onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didHideApplicationNotification), perform: inspection.applicationVisibilityChanged)
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnhideApplicationNotification), perform: inspection.applicationVisibilityChanged)
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification), perform: inspection.applicationVisibilityChanged)
    }

    // --- [APPLICATIONS]

    private var sidebar: some View {
        List(
            selection: Binding<ProcessInstance?>(get: { inspection.host }) { process in
                switch process {
                case inspection.host: return
                case nil where !applicationQuery.isEmpty: return
                default: inspection.open(process)
                }
            }
        ) {
            Section("Running Applications") {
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
                    }.padding(.vertical, 3).tag(application.process).help("\(application.displayName) · PID \(application.process.pid)")
                }
            }
        }.listStyle(.sidebar).searchable(text: $applicationQuery, placement: .sidebar, prompt: "Find an app").safeAreaInset(edge: .bottom) {
            let access =
                switch inspection.allowed {
                case true: (label: "Accessibility Allowed", symbol: "checkmark.circle")
                case false: (label: "Accessibility Required", symbol: "exclamationmark.circle")
                }
            HStack {
                Label(access.label, systemImage: access.symbol).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Refresh Applications", systemImage: "arrow.clockwise", action: inspection.reloadApplications).buttonStyle(.borderless).labelStyle(.iconOnly).help(
                    "Refresh running applications")
            }.padding(12)
        }
    }

    // --- [BROWSING]

    @ViewBuilder private var tree: some View {
        switch (inspection.allowed, inspection.root) {
        case (false, _):
            ContentUnavailableView {
                Label("Accessibility Access", systemImage: "accessibility")
            } description: {
                Text("Allow this app in System Settings to read the accessibility hierarchy of running apps.")
            } actions: {
                PermissionList([.init(AccessibilityClient.permission(), symbol: .system("accessibility"))])
            }
        case (_, .some):
            VStack(spacing: 0) {
                HierarchyView(inspection: inspection, treeQuery: $treeQuery)
                status
            }
        case (_, nil):
            VStack(spacing: 0) {
                ContentUnavailableView("Select an Application", systemImage: "macwindow", description: Text("Choose a running app or pick an element under the pointer."))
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
                    Label("Move the pointer over a control", systemImage: "cursorarrow.rays")
                    Text(timerInterval: interval).monospacedDigit().fixedSize().accessibilityHidden(true)
                case nil:
                    ProgressView().controlSize(.small)
                    Text("Reading accessibility data")
                }
                Spacer()
                Button("Cancel", action: inspection.cancelRequest).keyboardShortcut(.cancelAction)
            }.inspectorStatus()
        case (false, .failure(let error)?): Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled).inspectorStatus()
        case (false, .copied(let summary)?): Label(summary, systemImage: "checkmark").textSelection(.enabled).inspectorStatus()
        case (false, nil) where inspection.followsFocus: Label(inspection.focusIssue ?? "Following focus in the chosen app", systemImage: "viewfinder").inspectorStatus()
        case (false, nil): EmptyView()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { fileprivate func inspectorStatus() -> some View { font(.caption).padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.6)) } }
