internal import Algorithms
internal import Applications
internal import CoreGraphics
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct DevicesView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme

    var page: Navigation.Page = .devices

    var body: some View {
        @Bindable var store = session.store
        VStack(spacing: theme.spacing.section) {
            switch page {
            case .devices: inventory
            case .indicators: VisualIndicatorsView()
            case .profiles: ProfilesView()
            case .profile(let id):
                let profiles = store.preferences.profiles
                let assigned = session.devices.all.first { $0.isPointing && $0.isConnected && profiles.profile(for: $0.id) == id }
                PointerView(scope: .profile(id), device: assigned?.id).onChange(of: profiles.named[id: id] == nil, initial: true) { _, deleted in
                    (deleted && session.navigation.page == .profile(id) ? session.navigation : nil)?.back()
                }
            case .windows: WindowOptions(store: store)
            case .audio: AudioRoutes(settings: $store.preferences.audio)
            case .applications: ApplicationsView()
            case .application(let identifier): ApplicationsView(bundleID: identifier)
            case .input: InputOptions()
            case .keyboards: KeyboardsView()
            default: EmptyView()
            }
        }
    }

    @ViewBuilder private var inventory: some View {
        let visible = session.devices.all.filter { !$0.isBuiltIn && $0.kind != .mac }
        let (accessories, inputs) = visible.partitioned { $0.isPointing || $0.kind == .keyboard }
        GrantAdvisory()
        if let mac = session.devices.mac { PanelSection { DeviceRow(device: mac) } }
        if !inputs.isEmpty { PanelSection { ForEach(inputs) { DeviceRow(device: $0) } } }
        if !accessories.isEmpty { PanelSection { ForEach(accessories) { DeviceRow(device: $0) } } }
        PanelSection {
            ForEach([Navigation.Page.indicators, .profiles, .windows, .audio, .applications, .input, .keyboards], id: \.self) { destination in
                Button {
                    session.navigation.show(destination)
                } label: {
                    HStack(spacing: theme.spacing.xs) {
                        DisclosureSpace()
                        HStack(spacing: theme.spacing.md) {
                            Glyph(.system(destination.symbol)).alignedColumn(0, alignment: .center)
                            Text(destination.title).alignedColumn(1, width: .filling)
                            Image(systemName: "chevron.forward").textRole(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                    }
                }.buttonStyle(.menuRow(dismissesPanel: false))
            }
        }
    }
}

private struct InputOptions: View {
    private nonisolated struct Filter: Identifiable, Sendable {
        let id: pid_t
        let name: String
        let stages: String

        @concurrent static func overlapping() async throws(WindowServerError) -> [Self]? {
            let processID = ProcessInfo.processInfo.processIdentifier
            let (external, own) = try EventTap.installed().lazy.filter { tap in
                tap.enabled && tap.options == .defaultTap && tap.processBeingTapped == 0 && (tap.tapPoint == .cghidEventTap || tap.tapPoint == .cgSessionEventTap)
            }.partitioned { $0.tappingProcess == processID }
            let mask = own.lazy.map(\.eventsOfInterest).reduce(CGEventMask.zero, |)
            let processes = external.lazy.filter { $0.eventsOfInterest & mask != 0 }.grouped(by: \.tappingProcess).map { pid, taps in
                let name = ServerConnection.processDisplayName(of: pid) ?? String(localized: "Process \(pid)")
                let stages = Set(taps.map { $0.tapPoint == .cghidEventTap ? String(localized: "HID") : String(localized: "Session") })
                return Self(id: pid, name: name, stages: stages.sorted().formatted(.list(type: .and)))
            }
            return mask == 0 ? nil : processes.sorted(using: KeyPathComparator(\.name, comparator: .localizedStandard))
        }
    }

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @State private var filters: Result<[Filter]?, WindowServerError>?
    @State private var refresh = UUID()
    @State private var expanded = false

    var body: some View {
        @Bindable var store = session.store
        PanelSection {
            writers.panelRow().onHoverIntent { entered in refresh = entered ? UUID() : refresh }.task(id: refresh) {
                var changes = RunningApplication.listingChanges().makeAsyncIterator()
                while await changes.next(isolation: #isolation) != nil, !Task.isCancelled {
                    let result = await Result(catching: Filter.overlapping)
                    filters = Task.isCancelled ? filters : result
                }
            }
            Toggle("Unstick input", isOn: $store.preferences.input.unstick).help("Release held buttons and keys when a device stops reporting input").panelRow()
            Button("Release held input now", systemImage: "keyboard.chevron.compact.down", action: session.input.unstick).buttonStyle(.menuRow(dismissesPanel: false)).help(
                "Stop recording and release held buttons and keys")
            Button {
                session.navigation.present(.events)
            } label: {
                HStack {
                    Text("Events")
                    Spacer()
                    Image(systemName: "chevron.forward").textRole(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }.buttonStyle(.menuRow(dismissesPanel: false)).help("Show incoming events and the bindings they trigger")
        }
    }

    private var writers: some View {
        let held = session.motion.readings.filter { $0.value.isHeld }
        let named = Set(held.values.compactMap(\.heldBy))
        let devices = session.devices.all.filter { held[$0.id] != nil }
        let hint: String =
            switch filters {
            case _ where !named.isEmpty: named.sorted().formatted(.list(type: .and))
            case .success(let processes?)? where !processes.isEmpty: processes.map { String(localized: "\($0.name) can filter events at \($0.stages)") }.joined(separator: "\n")
            case .failure(let error)?: error.localizedDescription
            case .success(nil)?: String(localized: "No active input tap to compare")
            default: String(localized: "Inspect device setting changes and overlapping input filters")
            }
        return DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: spacing.sm) {
                ForEach(devices) { device in LabeledContent(device.name, value: held[device.id]?.heldBy ?? String(localized: "Unknown writer")) }
                switch filters {
                case .success(let processes?)?:
                    if processes.isEmpty {
                        Text("No overlapping input filters")
                    } else {
                        Text("These processes can change the same input events.").foregroundStyle(.secondary)
                        ForEach(processes) { filter in LabeledContent(filter.name, value: filter.stages).help("Process \(filter.id)") }
                    }
                case .success(nil)?: Text("No active input tap to compare")
                case .failure(let error)?: Text(error.localizedDescription)
                case nil: ProgressView().controlSize(.small)
                }
                Button("Refresh", systemImage: "arrow.clockwise") { refresh = UUID() }
            }.textRole(.callout).padding(.bottom, spacing.sm)
        } label: {
            LabeledContent("Other writers") {
                switch filters {
                case _ where !named.isEmpty: Text(named.count, format: .number).monospacedDigit()
                case _ where !held.isEmpty: Text("Unknown")
                case .success(let processes?)?: if processes.isEmpty { Text("None found") } else { Text("\(processes.count) possible") }
                case .success(nil)?: Text("Unknown")
                case .failure?: Text("Unavailable")
                case nil: ProgressView().controlSize(.small)
                }
            }
        }.disclosureGroupStyle(.header(edge: .leading, heading: .body)).help(hint)
    }
}
