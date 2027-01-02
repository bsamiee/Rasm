internal import Canvas
internal import Charts
internal import Color
internal import Files
internal import Foundation
private import HamvarIntents
internal import Host
internal import Interface
private import Privacy
private import PrivacyUI
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct BatteryMeter: View {
    private nonisolated enum Mark: CaseIterable, Hashable, Sendable {
        case low
        case charged

        struct Definition {
            let title: LocalizedStringResource
            let field: WritableKeyPath<Battery.Alerts, Double?> & Sendable
            let axis: AdjustableAxis
            let edge: Edge
            let tone: SolvedColorScheme.Role
            let delivery: (HUDSettings) -> (isOn: Bool, usesNotifications: Bool)
            let initial: (Battery) -> Double
        }

        static let scale = NumericScale(in: BatteryLevel.percentage, step: Battery.Alerts.increment)

        var definition: Definition {
            let scale = Self.scale
            let middle = scale.value(at: 0.5)
            func axis(_ title: LocalizedStringResource, _ limits: ClosedRange<Double>) -> AdjustableAxis { AdjustableAxis(title, on: scale, limits: limits, format: .percent.scale(1)) }
            switch self {
            case .low:
                let title: LocalizedStringResource = "Low battery"
                let axis = axis(title, scale.advance(scale.range.lowerBound, by: 1)...middle)
                return Definition(
                    title: title, field: \.low, axis: axis, edge: .trailing, tone: .primary, delivery: { (true, $0.alert == .notification) },
                    initial: { battery in axis.admitted.snap(battery.lowLevel ?? axis.admitted.range.lowerBound) })
            case .charged:
                let title: LocalizedStringResource = "Charged"
                let axis = axis(title, scale.advance(middle, by: 1)...scale.range.upperBound)
                return Definition(
                    title: title, field: \.charged, axis: axis, edge: .leading, tone: .secondary, delivery: { ($0.charged, $0.charged) }, initial: { _ in axis.admitted.range.upperBound })
            }
        }
    }

    let device: Device
    let battery: Battery

    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme
    @Environment(\.chartStyle.compactPlotHeight) private var historyHeight
    @State private var historyEnd: Date?
    @State private var active: Mark?
    @Edited private var alerts: Battery.Alerts

    init(device: Device, battery: Battery, store: DocumentModel<Preferences>) {
        (self.device, self.battery) = (device, battery)
        let id = device.id
        let levels = Binding(get: { store.devices.alerts(for: id, battery: battery) }, set: { store.devices.setAlerts($0, for: id, part: battery.part) })
        _alerts = Edited(levels, onEditingChanged: store.editing)
    }

    private var isInUse: Bool {
        let placement = device.proximity?.placement
        return switch battery.part {
        case _ where battery.isStale: false
        case .right: placement?.isInEar(.right) == true
        case .left: placement?.isInEar(.left) == true
        case .chargingCase: device.isLidClosed == false
        case .single, .combined, .position, .accessory, .service: false
        }
    }

    private var canNotify: Bool { session.access.permissions[.notifications()]?.allowsUse == true }

    private func level(_ mark: Mark) -> EditSession<Double> {
        let definition = mark.definition
        return $alerts.part(definition.field).map({ $0 ?? definition.initial(battery) }, { level, _ in level }).editing($active, as: mark)
    }

    private func enabled(_ mark: Mark) -> Binding<Bool> {
        let definition = mark.definition
        return $alerts.part(definition.field).binding.isPresent(or: definition.initial(battery))
    }

    var body: some View {
        let height = theme.menu.rowHeight - theme.spacing.lg
        let isOpen = historyEnd != nil
        let title = battery.id.label?.title ?? "Battery"
        let hint = isOpen ? Text("Hide battery history") : Text("Show battery history")
        let tint = battery.tone(low: alerts.low).opacity(theme.controls.inactiveOpacity)
        let meter = MeterOptions(.rule, thickness: height, tint: tint, freshness: battery.isStale ? .previous : .live)
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            HStack(spacing: theme.spacing.md) {
                Button {
                    historyEnd = isOpen ? nil : .now
                } label: {
                    Label {
                        Text(title)
                    } icon: {
                        Glyph(.system(battery.id.label?.symbol ?? battery.symbol)).foregroundStyle(.theme(isInUse ? .accent : .primary))
                    }
                }.buttonStyle(.plain).alignedColumn(4).help(battery.isStale ? Text("Last reading \(battery.date, style: .relative) ago") : hint).accessibilityValue(
                    isOpen ? Text("History visible") : Text("History hidden")
                ).accessibilityHint(hint)
                ProgressView(value: battery.level, total: Mark.scale.range.upperBound).progressViewStyle(.meter(meter)).labelsHidden().clipShape(theme.surfaceShape(.control)).overlay(
                    alignment: .bottom
                ) {
                    HStack(spacing: theme.spacing.xxs) {
                        battery.isCharging == true && !battery.isStale ? Glyph(.system("bolt.fill"), size: theme.spacing.md) : nil
                        Text(verbatim: active.map { level($0).value.formatted(.percent.scale(1)) } ?? battery.percent)
                    }.textRole(.caption).fontWeight(.semibold).monospacedDigit().allowsHitTesting(false)
                }.frame(height: height).accessibilityLabel(Text(title)).accessibilityValue(battery.percent).adjustmentMarker(value: level(.low), axis: Mark.low.definition.axis) {
                    bell(.low, height: height)
                }.adjustmentMarker(value: level(.charged), axis: Mark.charged.definition.axis) { bell(.charged, height: height) }.padding(.horizontal, theme.spacing.sm).help(
                    battery.part.rule == .combined ? Text("Drag a bell to change the alert for both earbuds") : Text("Drag a bell to change the alert"))
            }.frame(minHeight: theme.menu.rowHeight - theme.spacing.xs).contextMenu { commands }
            historyEnd.map { end in history(session.devices.history(for: device.id, part: battery.part), title: title, through: end) }
        }.opacity(battery.isStale ? theme.controls.disabledOpacity : 1).undoable(nil)
    }

    @ViewBuilder private var commands: some View {
        @Bindable var settings = session.settings
        let needsPermission = !canNotify && Mark.allCases.contains { mark in enabled(mark).wrappedValue && mark.definition.delivery(settings.indicators).usesNotifications }
        ForEach(Mark.allCases, id: \.self) { mark in Toggle(mark.definition.title, isOn: enabled(mark)) }
        Divider()
        Toggle("Charged notifications for all devices", isOn: $settings.indicators.charged)
        needsPermission ? Button("Allow notifications in Settings") { session.navigation.show(.settings) } : nil
        Button("Reset battery alerts") { $alerts.set(Battery.Alerts(low: battery.lowLevel)) }
    }

    private func bell(_ mark: Mark, height: CGFloat) -> some View {
        let definition = mark.definition
        let isEnabled = enabled(mark)
        let level = alerts[keyPath: definition.field]
        let delivery = definition.delivery(session.settings.indicators)
        let title = Text(definition.title)
        let label = level.map { Text("\(title) \($0, format: .percent.scale(1))") } ?? Text("\(title) off")
        let (symbol, tone, hint): (String, SolvedColorScheme.Role, Text) =
            switch (level, delivery) {
            case (nil, _): ("bell.slash", .secondary, label)
            case (.some, (false, _)): ("bell.slash", .secondary, Text("\(label). Charged notifications are off."))
            case (.some, (_, true)) where !canNotify: ("bell.badge", .warning, Text("\(label). Allow notifications in Settings."))
            case (.some, _): ("bell.fill", active == mark ? .primary : definition.tone, label)
            }
        return Glyph(.system(symbol), size: theme.spacing.md).foregroundStyle(.theme(tone)).frame(width: theme.spacing.md, height: height, alignment: .top).contentShape(.rect).help(hint)
            .accessibilityValue(hint).accessibilityAction(named: isEnabled.wrappedValue ? Text("Turn off") : Text("Turn on")) { isEnabled.wrappedValue.toggle() }
    }

    @ViewBuilder private func history(_ readings: [Battery], title: LocalizedStringResource, through date: Date) -> some View {
        let marks = Mark.allCases.filter { enabled($0).wrappedValue }
        let end = max(date, readings.last?.date ?? date)
        let data: ChartData<Date> = [ChartSeries(String(localized: title), samples: readings.map { .init($0.date, $0.level) })]
        let handles: [Canvas::ChartHandle<Mark>] = marks.map { mark in
            let definition = mark.definition
            return .init(
                id: mark, value: level(mark), axis: definition.axis, along: definition.edge,
                reset: (Text("Reset alert"), { $alerts.part(definition.field).set(Battery.Alerts(low: battery.lowLevel)[keyPath: definition.field]) }))
        }
        switch readings.first {
        case nil: Text("No recent readings").textRole(.caption).foregroundStyle(.secondary)
        case .some:
            SeriesChart(
                data, positions: ChartDimension("Time", format: .dateTime.hour().minute()), values: ChartDimension("Battery", format: .percent.scale(1)),
                style: .line(interpolation: .stepEnd, points: .spaced()), guides: marks.map { ChartGuide(.value(level($0).value), tone: active == $0 ? .accent : .secondary) },
                positionDomain: end.addingTimeInterval(-session.devices.timing.batteryHistory)...end, valueDomain: Mark.scale.range
            ).chartHandles(handles, active: $active).frame(height: historyHeight).accessibilityLabel("Battery history")
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension Battery.Alerts {
    static let increment = 5.0
    static let warningMargin = 2 * increment
}

extension Battery {
    func tone(low: Double?) -> SolvedColorScheme.Role {
        switch low {
        case let low? where reading.level <= low: .destructive
        case let low? where reading.level <= low + Battery.Alerts.warningMargin: .warning
        case .some, nil: .success
        }
    }
}
