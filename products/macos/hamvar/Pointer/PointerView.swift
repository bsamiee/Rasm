internal import Algorithms
internal import Color
internal import Foundation
internal import HIDDevices
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum PointerSubject: CaseIterable, Identifiable, Sendable {
    case tracking, wheel, thumb, padTracking, padScroll, click

    var id: Self { self }
    var trackpad: Bool { self == .padTracking || self == .padScroll || self == .click }
    var kind: Device.Kind { trackpad ? .trackpad : .mouse }
    static let devices: [Self] = [.tracking, .padTracking]
    var first: Self { trackpad ? .padTracking : .tracking }
    var group: [Self] { Self.allCases.filter { $0.trackpad == trackpad } }

    var title: LocalizedStringResource {
        switch self {
        case .tracking, .padTracking: "Tracking"
        case .wheel: "Scroll Wheel"
        case .thumb: "Thumb Wheel"
        case .padScroll: "Scroll"
        case .click: "Click"
        }
    }

    var heading: LocalizedStringResource { trackpad ? "Trackpad · \(String(localized: title))" : "Mouse · \(String(localized: title))" }

    var path: WritableKeyPath<PointerSettings, PointerSettings.Path?>? {
        switch self {
        case .tracking: \.tracking
        case .wheel: \.wheel
        case .thumb: \.thumb
        case .padTracking: \.padTracking
        case .padScroll: \.padScroll
        case .click: nil
        }
    }

    var speed: WritableKeyPath<PointerSettings, Double?>? {
        switch self {
        case .tracking: \.speed
        case .wheel, .thumb: \.scrollingSpeed
        case .padTracking: \.padSpeed
        case .padScroll: \.padScrollingSpeed
        case .click: nil
        }
    }

    func fields(in settings: PointerSettings) -> [LocalizedStringResource] {
        func field<Value>(_ path: KeyPath<PointerSettings, Value?>, _ label: LocalizedStringResource) -> LocalizedStringResource? { settings[keyPath: path] == nil ? nil : label }
        let common = [path.flatMap { field($0, "Curve") }, self == .thumb ? nil : speed.flatMap { field($0, "Speed") }]
        let fields: [LocalizedStringResource?] =
            switch self {
            case .tracking: [field(\.acceleration, "Acceleration"), field(\.trackingCurve, "Custom curve"), field(\.dpi, "Sensor"), field(\.axes, "Axes")]
            case .wheel:
                [
                    field(\.wheelCurve, "Custom curve"), field(\.fineSteps, "Fine steps"), field(\.wheelDuration, "Duration"), field(\.wheelEasing, "Easing"), field(\.wheelDirection, "Direction"),
                    field(\.release, "Release")
                ]
            case .thumb:
                [field(\.thumbCurve, "Custom curve"), field(\.thumbFineSteps, "Fine steps"), field(\.thumbDuration, "Duration"), field(\.thumbEasing, "Easing"), field(\.thumbDirection, "Direction")]
            case .padTracking: [field(\.padTrackingCurve, "Custom curve"), field(\.withMouse, "With a mouse")]
            case .padScroll: [field(\.inertia, "Inertia"), field(\.padScrollCurve, "Custom curve"), field(\.glide, "Glide"), field(\.padDirection, "Direction")]
            case .click: [field(\.click, "Click"), field(\.forceClick, "Force Click"), field(\.tapToClick, "Tap to click"), field(\.dragging, "Dragging"), field(\.quietClick, "Quiet Click")]
            }
        return (common + fields).compactMap(\.self)
    }
}

struct PointerView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme

    @State private var selected: Device.ID?
    @State private var pages: [Device.ID: PointerSubject] = [:]
    @State private var adding = false
    @State private var forward = true
    @State private var width: CGFloat = 0

    private let scope: Profiles.Scope?

    init(scope: Profiles.Scope? = nil, device: Device.ID? = nil) {
        self.scope = scope
        _selected = State(initialValue: device)
    }

    var body: some View {
        let readings = session.motion.readings
        let units = session.devices.all.filter { $0.isConnected && readings[$0.id] != nil }
        let profiles = session.store.preferences.profiles
        let active = session.motion.active
        let choices = PointerSubject.devices.compactMap { start -> Device? in
            let matching = units.filter { $0.kind == start.kind }
            let assigned = scope.flatMap { scope in matching.first { profiles.profile(for: $0.id).map(Profiles.Scope.profile) == scope } }
            let order = [selected, assigned?.id, active, session.devices.lastUsed(start.kind)]
            return order.compacted().firstNonNil { matching[id: $0] } ?? matching.first
        }
        let current = [selected, active].compacted().firstNonNil { id in choices.first { $0.id == id } } ?? choices.first
        let editor = Group {
            switch current {
            case let device?:
                let shown = pages[device.id] ?? (device.kind == .trackpad ? .padTracking : PointerSubject.tracking)
                PanelSection {
                    header(shown, device: device, choices: choices).contextMenu {
                        ForEach(units) { unit in
                            Button {
                                selected = unit.id
                            } label: {
                                Label(unit.name, systemImage: unit.id == device.id ? "checkmark" : unit.kind.symbol)
                            }
                        }
                    }.panelRow()
                    rows(shown, device: device, reading: readings[device.id], explicitOnly: false)
                }
            case nil: ContentUnavailableView("No pointing device", systemImage: "computermouse", description: Text("Connect a mouse or trackpad to adjust its response."))
            }
        }
        VStack(spacing: theme.spacing.section) {
            switch scope {
            case let scope?:
                let settings = profiles.settings(in: scope)
                ForEach(PointerSubject.allCases.filter { !$0.fields(in: settings).isEmpty }) { subject in
                    let device = choices.first { $0.kind == subject.kind }
                    PanelSection(subject.heading) { rows(subject, device: device, reading: device.flatMap { readings[$0.id] }, explicitOnly: true) }
                }
                DisclosureGroup("Add Values", isExpanded: $adding) { editor }
            case nil: editor
            }
        }.undoable(nil).onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }

    private func rows(_ subject: PointerSubject, device: Device?, reading: Motion.Reading?, explicitOnly: Bool) -> some View {
        let application = scope == nil ? session.motion.application : nil
        let destination = scope ?? device.flatMap { session.store.preferences.profiles.profile(for: $0.id) }.map(Profiles.Scope.profile) ?? .shared
        let connections = device?.interfaces.mapValues(\.connectionID)
        return PointerRows(
            subject: subject, reading: reading, store: session.store, scope: destination, application: application, explicitOnly: explicitOnly, live: scope == nil,
            width: max(0, width - theme.spacing.contentPadding * 2)
        ) { unit in
            forward = false
            pages[unit] = .wheel
        }.id(device?.id).id(connections).id(subject).id(destination).id(application)
    }

    private func header(_ shown: PointerSubject, device: Device, choices: [Device]) -> some View {
        let group = shown.group
        let selection = Binding(get: { shown.first }, set: { start in selected = choices.first { $0.kind == start.kind }?.id })
        func position() -> Int { (group.firstIndex(of: pages[device.id] ?? shown) ?? group.startIndex) + 1 }
        let page = Binding(
            get: position,
            set: { next in
                forward = next > position()
                pages[device.id] = group[next - 1]
            })
        return HStack(spacing: theme.spacing.md) {
            TabRow("Device", PointerSubject.devices, selection: selection) { start in
                let unit = choices.first { $0.kind == start.kind }
                let name = unit?.name ?? String(localized: start.trackpad ? "No trackpad connected" : "No mouse connected")
                return PickerOption(name, icon: .system(start.kind.symbol), isDisabled: unit == nil) { label in label.help(name) }
            }.buttonSizing(.fitted).labelStyle(.iconOnly)
            step(shown, device: device.id, forward: false)
            ZStack(alignment: .leading) {
                ForEach(PointerSubject.allCases) { Text($0.title).hidden().accessibilityHidden(true) }
                Text(shown.title).id(shown).transition(.push(from: forward ? .trailing : .leading)).accessibilityAddTraits(.isHeader)
            }.fixedSize().clipped().motionAnimation(.snappy, value: shown, fallback: .cut)
            step(shown, device: device.id, forward: true)
            PageIndicator(page: page, count: group.count, boundary: .wrap, title: { Text(group[$0 - 1].title) }) { _, selected, _ in
                Capsule().fill(.theme(selected ? .primary : .borderSubtle)).frame(height: theme.spacing.xxs)
            }
        }.buttonStyle(.plain)
    }

    private func step(_ shown: PointerSubject, device: Device.ID, forward: Bool) -> some View {
        let target = RovingFocus.step(in: shown.group, current: shown, offset: forward ? 1 : -1, boundary: .wrap) ?? shown
        let label: LocalizedStringResource = forward ? "Next subject" : "Previous subject"
        return Button {
            self.forward = forward
            pages[device] = target
        } label: {
            Image(systemName: forward ? "chevron.forward" : "chevron.backward").padding(theme.spacing.xs).contentShape(.rect)
        }.accessibilityLabel(Text(label)).accessibilityValue(Text(target.title)).help(Text(target.title))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerSettings {
    nonisolated var titles: [String] {
        PointerSubject.allCases.flatMap { subject in
            let page = String(localized: subject.heading)
            return subject.fields(in: self).map { String(localized: "\(page) · \(String(localized: $0))") }
        }
    }
}
