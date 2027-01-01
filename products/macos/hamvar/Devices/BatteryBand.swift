internal import Canvas
internal import Charts
internal import Color
internal import Foundation
private import HamvarIntents
internal import Host
internal import Interface
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct BatteryBand: View {
    let device: Device
    let battery: Battery

    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme
    @State private var historyEnd: Date?
    @Edited private var alerts: Battery.Alerts

    init(device: Device, battery: Battery, store: SettingsStore) {
        (self.device, self.battery) = (device, battery)
        let id = device.id
        let levels = Binding(get: { store.preferences.devices.alerts(for: id, battery: battery) }, set: { store.preferences.devices.setAlerts($0, for: id, part: battery.part) })
        _alerts = Edited(levels, onEditingChanged: store.editingChanged)
    }

    private var part: (title: LocalizedStringResource, symbol: String) { battery.part.snapshot.label ?? ("Battery", "battery.25percent") }

    private var activePart: Bool {
        let placement = device.proximity?.placement
        return switch battery.part {
        case .right: placement?.isInEar(.right) == true
        case .left: placement?.isInEar(.left) == true
        case .enclosure: device.isLidClosed == false
        case .single, .combined: false
        }
    }

    private nonisolated enum Mark: CaseIterable, Hashable, Sendable {
        case low
        case charged

        static let scale = NumericScale(in: 0...100, step: 5)
        static let lowRange = scale.advance(scale.range.lowerBound, by: 1)...scale.value(at: 0.5)

        var title: LocalizedStringResource { self == .low ? "Low battery" : "Charged" }
        var field: WritableKeyPath<Battery.Alerts, Double?> { self == .low ? \.low : \.charged }

        func usesNotifications(_ indicators: IndicatorSettings) -> Bool { self == .low ? indicators.alert == .notification : indicators.charged }

        var axis: AdjustableAxis {
            let scale = Self.scale
            let limits = self == .low ? Self.lowRange : scale.advance(Self.lowRange.upperBound, by: 1)...scale.range.upperBound
            return AdjustableAxis(title, on: scale, limits: limits, format: .percent.scale(1))
        }

        func initial(for battery: Battery) -> Double {
            let admitted = axis.admitted
            return self == .low ? admitted.snap(battery.lowWarningLevel ?? admitted.range.lowerBound) : admitted.range.upperBound
        }
    }

    @State private var active: Mark?

    private func level(_ mark: Mark) -> EditSession<Double> { $alerts.part(mark.field).map({ $0 ?? mark.initial(for: battery) }, { level, _ in level }).editing($active, as: mark) }

    var body: some View {
        @Bindable var store = session.store
        let height = theme.menu.rowHeight - theme.spacing.lg
        let description = part
        let open = historyEnd != nil
        let hint = open ? Text("Hide battery history") : Text("Show battery history")
        let tint = battery.tone(low: alerts.low).opacity(theme.controls.inactiveOpacity)
        let meter = MeterOptions(.rule, thickness: height, tint: tint, currency: battery.isStale ? .previous : .live)
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            HStack(spacing: theme.spacing.md) {
                Button {
                    historyEnd = open ? nil : .now
                } label: {
                    Label {
                        Text(description.title)
                    } icon: {
                        Glyph(.system(description.symbol)).foregroundStyle(.theme(activePart && !battery.isStale ? .accent : .primary))
                    }
                }.buttonStyle(.plain).alignedColumn(4).help(battery.isStale ? Text("Last reading \(battery.date, style: .relative) ago") : hint).accessibilityValue(
                    open ? Text("History visible") : Text("History hidden")
                ).accessibilityHint(hint)
                ProgressView(value: battery.level, total: Mark.scale.range.upperBound).progressViewStyle(.meter(meter)).labelsHidden().clipShape(theme.surfaceShape(.control)).overlay(
                    alignment: .bottom
                ) {
                    HStack(spacing: theme.spacing.xxs) {
                        if battery.charging == true, !battery.isStale { Glyph(.system("bolt.fill"), size: theme.spacing.md) }
                        Text(active.map { level($0).value.formatted(.percent.scale(1)) } ?? battery.percent)
                    }.textRole(.caption).fontWeight(.semibold).monospacedDigit().allowsHitTesting(false)
                }.frame(height: height).accessibilityLabel(Text(description.title)).accessibilityValue(battery.percent).adjustmentMarker(value: level(.low), axis: Mark.low.axis) {
                    bell(.low, height: height)
                }.adjustmentMarker(value: level(.charged), axis: Mark.charged.axis) { bell(.charged, height: height) }.padding(.horizontal, theme.spacing.sm).help(
                    battery.part.rule == .combined ? Text("Drag a bell to change the alert for both earbuds") : Text("Drag a bell to change the alert"))
            }.frame(minHeight: theme.menu.rowHeight - theme.spacing.xs).contextMenu {
                ForEach(Mark.allCases, id: \.self) { mark in Toggle(isOn: enabled(mark)) { Text(mark.title) } }
                Divider()
                Toggle("Charged notifications for all devices", isOn: $store.preferences.indicators.charged)
                if !session.access.notifications, Mark.allCases.contains(where: { $0.usesNotifications(store.preferences.indicators) && alerts[keyPath: $0.field] != nil }) {
                    Button("Allow notifications in Settings") { session.navigation.show(.settings) }
                }
                Button("Reset battery alerts") { $alerts.set(Battery.Alerts(low: battery.lowWarningLevel)) }
            }
            if let historyEnd { history(session.devices.history(for: device.id, part: battery.part), through: historyEnd) }
        }.opacity(battery.isStale ? theme.controls.disabledOpacity : 1).undoable(nil)
    }

    private func enabled(_ mark: Mark) -> Binding<Bool> { Binding(get: { alerts[keyPath: mark.field] != nil }, set: { on in $alerts.part(mark.field).set(on ? mark.initial(for: battery) : nil) }) }

    private func bell(_ mark: Mark, height: CGFloat) -> some View {
        let value = alerts[keyPath: mark.field]
        let indicators = session.store.preferences.indicators
        let title = Text(mark.title)
        let label = value.map { Text("\(title) \($0, format: .percent.scale(1))") } ?? Text("\(title) off")
        let (symbol, tone, hint): (String, SolvedColorScheme.Role, Text) =
            switch value {
            case nil: ("bell.slash", .secondary, label)
            case _ where mark == .charged && !indicators.charged: ("bell.slash", .secondary, Text("\(label). Charged notifications are off."))
            case _ where !session.access.notifications && mark.usesNotifications(indicators): ("bell.badge", .warning, Text("\(label). Allow notifications in Settings."))
            default: ("bell.fill", mark == .low || active == mark ? .primary : .secondary, label)
            }
        return Glyph(.system(symbol), size: height / 2).foregroundStyle(.theme(tone)).frame(width: height / 2, height: height, alignment: .top).contentShape(.rect).help(hint).accessibilityValue(hint)
            .accessibilityAction(named: value == nil ? Text("Turn on") : Text("Turn off")) { enabled(mark).wrappedValue.toggle() }
    }

    @ViewBuilder private func history(_ readings: [Battery], through date: Date) -> some View {
        if readings.isEmpty {
            Text("No recent readings").textRole(.caption).foregroundStyle(.secondary)
        } else {
            let data: ChartData<Date> = [ChartSeries(String(localized: part.title), samples: readings.map { .init($0.date, $0.level) })]
            let enabled = Mark.allCases.filter { alerts[keyPath: $0.field] != nil }
            let guides: [ChartGuide<Date>] = enabled.map { ChartGuide(.value(level($0).value), tone: active == $0 ? .accent : .secondary) }
            let handles: [Canvas::ChartHandle<Mark>] = enabled.map { mark in
                .init(id: mark, value: level(mark), axis: mark.axis, along: mark == .low ? .trailing : .leading, reset: Text("Reset alert"))
            }
            let end = max(date, readings.last?.date ?? date)
            SeriesChart(
                data, positions: ChartDimension("Time", format: .dateTime.hour().minute()), values: ChartDimension("Battery", format: .percent.scale(1)),
                style: .line(interpolation: .stepEnd, points: .spaced()), guides: guides, positionDomain: end.addingTimeInterval(-Battery.retention)...end, valueDomain: Mark.scale.range
            ).chartHandles(
                handles, active: $active,
                onClick: { mark, modifiers, _ in
                    let reset = theme.adjustment.reset
                    let target = !reset.isEmpty && modifiers.isSuperset(of: reset) ? $alerts.part(mark.field) : nil
                    target?.set(Battery.Alerts(low: battery.lowWarningLevel)[keyPath: mark.field])
                }
            ).frame(height: theme.menu.rowHeight * 2 + theme.spacing.sm).accessibilityLabel("Battery history")
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Battery {
    func tone(low: Double?) -> SolvedColorScheme.Role {
        switch low {
        case let low? where level <= low: .destructive
        case let low? where level <= low + 10: .warning
        default: .success
        }
    }
}
