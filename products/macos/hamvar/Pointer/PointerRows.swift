internal import Canvas
internal import Color
internal import Containers
internal import CoreGraphics
internal import Files
internal import Foundation
internal import HIDDevices
internal import Host
private import Hosting
internal import InputMapping
internal import Interface
internal import Pointer
internal import SwiftUI
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

struct PointerRows: View {
    private struct Hold {
        let parameter: PointerBar.Parameter
        let reading: Motion.Reading?
        let values: [(id: PointerBar.Parameter, value: Double)]

        init(_ id: PointerBar.Parameter, in bars: [PointerBar], reading: Motion.Reading?) {
            let related = id == .knee ? [id, .acceleration] : [id]
            (parameter, self.reading, values) = (id, reading, related.compactMap { id in bars.first { bar in bar.id == id }.map { bar in (id, bar.field.edit.value) } })
        }

        func settle(_ bars: [PointerBar]) {
            let changed = values.compactMap { id, value in bars.first { bar in bar.id == id && bar.field.edit.value != value }.map { bar in (bar: bar, value: value) } }
            changed.prefix(1).forEach { bar, value in bar.indicateChange(from: value) }
        }
    }

    let subject: PointerSubject
    let reading: Motion.Reading?
    let scope: ScopedSettings<Profile, Device.ID, String>.Scope
    let application: String?
    let explicitOnly: Bool
    let live: Bool
    let width: CGFloat
    let openWheel: (Device.ID) -> Void

    @State private var cache = ResponsePlot.Cache()
    @Environment(\.theme.controls.disabledOpacity) private var disabledOpacity
    @Environment(\.chartStyle.marks) private var marks
    @Environment(\.hairlineWidth) private var hairline

    @Environment(Session.self) private var session
    @Edited private var profiles: ScopedSettings<Profile, Device.ID, String>

    @FocusState private var entry: PointerBar.Parameter?
    @State private var hover: PointerBar.Parameter?
    @State private var selection: PointerBar.Parameter?
    @State private var held: Hold?

    init(
        subject: PointerSubject, reading: Motion.Reading?, store: DocumentModel<Preferences>, scope: ScopedSettings<Profile, Device.ID, String>.Scope, application: String?, explicitOnly: Bool,
        live: Bool, width: CGFloat, openWheel: @escaping (Device.ID) -> Void
    ) {
        (self.subject, self.reading, self.scope, self.application, self.explicitOnly) = (subject, reading, scope, application, explicitOnly)
        (self.live, self.width) = (live, width)
        self.openWheel = openWheel
        @Bindable var settings = store
        _profiles = Edited($settings.profiles, onEditingChanged: store.editing)
    }

    // --- [EDITING]

    private func editor(isBound: Bool) -> PointerEditor {
        let sampling = max(Double(hairline), marks.curveSegmentLength)
        let isIndicated = live && reading != nil && !isBound
        return PointerEditor(
            subject: subject, reading: held?.reading ?? reading, profiles: $profiles, scope: scope, application: application, applicationNames: session.actions.applicationNames,
            explicitOnly: explicitOnly, cache: cache, resolution: explicitOnly ? 0 : Int((Double(width) / sampling).rounded(.up)), denseTickLimit: marks.denseTickLimit,
            indicate: { [session, subject] notice in session.indicators.present(isIndicated ? notice.map { notice in HUDRequest(notice, for: subject) } : nil) },
            report: { error in session.report(error) })
    }

    private func activity(_ bars: [PointerBar]) -> Binding<PointerBar.Parameter?> {
        Binding(
            get: { held?.parameter },
            set: { parameter in
                let last = held
                held = parameter.map { id in Hold(id, in: bars, reading: reading) }
                last?.settle(bars)
            })
    }

    private var binding: TriggerBinding<ActionValue>? {
        let unit = subject == .thumb && !explicitOnly ? reading : nil
        return unit.flatMap { unit in
            let match = session.input.binding(for: .wheel(unit.response.hardware.thumbwheel == nil ? .horizontal : .depth), device: unit.id)
            return match?.disposition == .pass ? nil : match
        }
    }

    // --- [BODY]

    var body: some View {
        let binding = self.binding
        let editor = self.editor(isBound: binding != nil)
        switch subject {
        case .click: click(editor)
        case .thumb where !explicitOnly && reading.map(isUnmeasured) != false: notice("Turn a horizontal wheel to measure its response.")
        case .tracking, .wheel, .thumb, .padTracking, .padScroll: response(editor, binding: binding)
        }
        explicitOnly
            ? nil
            : ForEach(reading.map { reading in reading.failures.values.map(\.localizedDescription).sorted() } ?? [], id: \.self) { failure in
                Text(verbatim: failure).textRole(.caption).foregroundStyle(.theme(.info)).modifier(RowMetrics.detail)
            }
    }

    private func isUnmeasured(_ reading: Motion.Reading) -> Bool { reading.response.hardware.thumbwheel == nil && reading.response.measured.rates(along: .horizontal).maximum == nil }

    private func notice(_ message: LocalizedStringResource) -> some View { Text(message).textRole(.caption).foregroundStyle(.secondary).modifier(RowMetrics.detail) }

    @ContentBuilder private func response(_ editor: PointerEditor, binding: TriggerBinding<ActionValue>?) -> some View {
        switch Result(catching: { () throws(PointerError) in try editor.response() }) {
        case .success(let plot):
            plot.map { plot in chart(plot, isBound: binding != nil) }
            controls(editor, plot: plot, binding: binding)
        case .failure(let error):
            explicitOnly ? nil : refusal(error)
            controls(editor, plot: nil, binding: binding)
        }
    }

    private func refusal(_ error: PointerError) -> some View {
        let message: LocalizedStringResource? =
            switch error {
            case .missingInterval: subject.spec.response?.missing
            case .missingDensity: "Display or sensor measurements unavailable"
            case .unsupportedDomain: "The device does not report this curve."
            default: nil
            }
        return (message.map { message in Text(message) } ?? Text(verbatim: error.localizedDescription)).foregroundStyle(.secondary).modifier(RowMetrics.detail)
    }

    // --- [CONTROLS]

    @ContentBuilder private func controls(_ editor: PointerEditor, plot: ResponsePlot?, binding: TriggerBinding<ActionValue>?) -> some View {
        let showsSystem = !editor.usesCustom || explicitOnly
        editor.responseField(\.path).map { field in
            Picker("Curve", selection: field.edit.binding) {
                Text("System").tag(ResponseSettings.Path.system)
                Text("Custom").tag(ResponseSettings.Path.custom)
            }.pickerStyle(.segmented).pointerRow(field)
        }
        explicitOnly || !editor.usesCustom ? nil : route(editor)
        plot.map(bars)
        explicitOnly || showsSystem && plot?.bar(.speed) == nil ? systemSpeed(editor) : nil
        explicitOnly ? savedCurve(editor) : nil
        switch subject {
        case .tracking:
            showsSystem ? toggle("Acceleration", editor.responseField(\.isAccelerated)) : nil
            sensor(editor, plot: plot)
            reportRate(editor)
            editor.responseField(\.buttonMode).map { field in
                Picker("Button mode", selection: field.edit.binding) {
                    Text("Standard").tag(PointerFilter.ButtonMode.standard)
                    Text("Swap left and right").tag(PointerFilter.ButtonMode.swapped)
                    Text("Both buttons left-click").tag(PointerFilter.ButtonMode.bothLeft)
                }.pointerRow(field)
            }
            axes(editor)
        case .padTracking:
            axes(editor)
            explicitOnly || reading?.observed.trackpad.isIgnoredWithMouse != nil
                ? editor.field(\.trackpad.isIgnoredWithMouse).map { field in
                    Toggle("Use trackpad with a mouse", isOn: field.edit.map({ isIgnored in !isIgnored }, { isUsed, _ in !isUsed }).binding).pointerRow(field)
                } : nil
        case .wheel:
            timing(editor, isBound: false)
            direction(editor)
            wheelMode(editor)
            release(editor, plot: plot)
            scrollAxes(editor)
        case .thumb:
            editor.sharesWheel && !explicitOnly ? shared : nil
            timing(editor, isBound: binding != nil)
            direction(editor)
            binding.map(bound)
        case .padScroll:
            showsSystem ? toggle("Inertia", editor.field(\.trackpad.usesMomentumScroll)) : nil
            glide(editor)
            direction(editor)
            scrollAxes(editor)
        case .click: EmptyView()
        }
    }

    @ContentBuilder private func route(_ editor: PointerEditor) -> some View {
        switch subject {
        case .wheel, .thumb: LabeledContent("Path") { editor.isPosted ? Text("Posted by \(AppIdentity.displayName)") : Text("System filter") }.modifier(Theme.panel.menu.row)
        case .tracking, .padTracking, .padScroll, .click: EmptyView()
        }
    }

    private func toggle(_ title: LocalizedStringResource, _ field: PointerField<Bool>?) -> some View { field.map { field in Toggle(title, isOn: field.edit.binding).pointerRow(field) } }

    private func saved<Value>(_ name: LocalizedStringResource, _ field: PointerField<Value>?, content: (Value) -> Text) -> some View {
        field.map { field in
            let value = content(field.edit.value)
            return LabeledContent(name) {
                value.foregroundStyle(.secondary)
                Button("Remove", action: field.edit.reset).buttonStyle(.plain)
            }.pointerRow(field)
        }
    }

    @ContentBuilder private func savedCurve(_ editor: PointerEditor) -> some View {
        saved("Custom curve", editor.responseField(\.curve)) { request in
            let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
            return Text("\(format.format(request.low)) × \(format.format(request.ratio))")
        }
        saved("Custom curve", editor.responseField(\.parameters)) { _ in Text("Saved") }
    }

    private func systemSpeed(_ editor: PointerEditor) -> some View {
        let field = explicitOnly ? editor.responseField(\.speed) : editor.sharesWheel ? nil : subject.spec.response.flatMap { response in editor.field(response.speed) }
        let stops =
            subject.spec.response.map { spec in
                let choices = Result { () throws(PointerError) in try reading?.response.indices(for: spec.filter, along: spec.axis) }
                return (choices.success ?? nil) ?? spec.filter.systemIndices(for: subject.spec.kind == .trackpad ? .trackpad : .mouse)
            } ?? []
        return field.flatMap { field in NumericScale.choices(stops, position: .linear).map { scale in bar(PointerBar(id: .systemSpeed, field: field, scale: scale, digits: 4, ticks: true)) } }
    }

    @ContentBuilder private func sensor(_ editor: PointerEditor, plot: ResponsePlot?) -> some View {
        switch plot?.bar(.sensor) ?? editor.sensor() {
        case let sensor?: bar(sensor)
        case nil: saved("Sensor", editor.field(\.hardware.dpi)) { dpi in Text("\(Int(dpi)) dpi") }
        }
    }

    @ContentBuilder private func reportRate(_ editor: PointerEditor) -> some View {
        let supported = reading?.response.hardware.interval?.supported ?? []
        switch supported.isEmpty {
        case true: saved("Report rate", editor.field(\.hardware.reportInterval)) { interval in Text("\(interval) ms") }
        case false:
            editor.field(\.hardware.reportInterval).map { field in
                Picker("Report rate", selection: field.edit.binding) {
                    ForEach(supported, id: \.self) { interval in
                        let rate = Duration.seconds(1) / .milliseconds(Int(interval))
                        Text("\(rate, format: .number.precision(.fractionLength(0...1))) Hz").tag(interval)
                    }
                }.pointerRow(field)
            }
        }
    }

    @ContentBuilder private func wheelMode(_ editor: PointerEditor) -> some View {
        editor.field(\.hardware.ratchet).map { field in
            Picker("Wheel mode", selection: field.edit.binding) {
                Text("Free spin").tag(HIDPP.SmartShift.Mode.freeSpin)
                Text("Ratchet").tag(HIDPP.SmartShift.Mode.ratchet)
            }.pointerRow(field)
        }
        switch reading?.response.hardware.shift?.torqueRange {
        case let limits?:
            editor.field(\.hardware.torque, defaultValue: reading?.response.hardware.shift?.defaultTorque).map { field in
                Stepper(value: field.edit.binding, in: limits) { LabeledContent("Torque") { Text("\(field.edit.value)%") } }.pointerRow(field)
            }
        case nil: saved("Torque", editor.field(\.hardware.torque)) { torque in Text("\(torque)%") }
        }
    }

    private func scrollAxes(_ editor: PointerEditor) -> some View {
        editor.field(\.wheelTransform, fallback: .init()).map { field in
            DisclosureGroup("Scroll axes") {
                Picker("Axis order", selection: field.edit.part(\.permutation).binding) {
                    ForEach(WheelEvent.Transform.Permutation.allCases, id: \.self) { order in Text(verbatim: order.rawValue.uppercased()).tag(order) }
                }
                LabeledContent("Horizontal") { NumberField("Horizontal", value: field.edit.part(\.scale.x)) }
                LabeledContent("Vertical") { NumberField("Vertical", value: field.edit.part(\.scale.y)) }
                LabeledContent("Depth") { NumberField("Depth", value: field.edit.part(\.scale.z)) }
            }.pointerRow(field)
        }
    }

    @ContentBuilder private func axes(_ editor: PointerEditor) -> some View {
        editor.field(\.conversion, fallback: .init(isEnabled: false, modifiers: .maskAlternate)).map { field in
            DisclosureGroup("Motion to scroll") {
                Toggle("Scroll with pointer movement", isOn: field.edit.part(\.isEnabled).binding)
                let flags = field.edit.part(\.modifiers).map(CGEventFlags.init(rawValue:), { flags, current in flags.isEmpty ? current : flags.rawValue })
                DisclosureGroup("While holding") {
                    Toggle("Option", isOn: flags.part(\.[contains: .maskAlternate]).binding)
                    Toggle("Control", isOn: flags.part(\.[contains: .maskControl]).binding)
                    Toggle("Shift", isOn: flags.part(\.[contains: .maskShift]).binding)
                    Toggle("Command", isOn: flags.part(\.[contains: .maskCommand]).binding)
                }
                LabeledContent("Horizontal") { NumberField("Horizontal", value: field.edit.part(\.scale.x)) }
                LabeledContent("Vertical") { NumberField("Vertical", value: field.edit.part(\.scale.y)) }
                LabeledContent("Motion threshold") { NumberField("Motion threshold", value: field.edit.part(\.threshold), scale: .init(in: 0 ... .infinity), unit: Text("pt")) }
                LabeledContent("Recent motion") {
                    NumberField("Recent motion", value: field.edit.part(\.recent).binding.units(of: .milliseconds(1)), scale: .init(in: 0 ... .infinity), unit: Text("ms"))
                }
                LabeledContent("Direction lock") { NumberField("Direction lock", value: field.edit.part(\.directionLock), scale: .init(in: 0 ... .infinity), unit: Text("×")) }
                LabeledContent("Release delay") {
                    NumberField("Release delay", value: field.edit.part(\.release).binding.units(of: .milliseconds(1)), scale: .init(in: 0 ... .infinity), unit: Text("ms"))
                }
                LabeledContent("Inertia") { NumberField("Inertia", value: field.edit.part(\.momentum).binding.units(of: .milliseconds(1)), scale: .init(in: 0 ... .infinity), unit: Text("ms")) }
            }.pointerRow(field)
        }
        editor.field(\.axes, fallback: .init()).map { field in
            DisclosureGroup("Axes") {
                LabeledContent("Rotation") { NumberField("Rotation", value: field.edit.part(\.rotation), unit: Text("rad")) }
                Toggle("Swap horizontal and vertical", isOn: field.edit.part(\.isSwapped).binding)
                Toggle("Discard horizontal motion", isOn: field.edit.part(\.discarded[contains: .horizontal]).binding)
                Toggle("Discard vertical motion", isOn: field.edit.part(\.discarded[contains: .vertical]).binding)
                HStack {
                    LabeledContent("Horizontal") { NumberField("Horizontal", value: field.edit.part(\.scale.x)) }
                    LabeledContent("Vertical") { NumberField("Vertical", value: field.edit.part(\.scale.y)) }
                }.monospacedDigit().help("Use negative values to reverse the corresponding axis.")
            }.pointerRow(field)
        }
    }

    // --- [SCROLLING]

    private var shared: some View {
        reading.map { unit in LabeledContent("Speed") { Button("Follows Scroll Wheel") { openWheel(unit.id) }.buttonStyle(.link).help("Edit the shared scroll curve") }.modifier(Theme.panel.menu.row) }
    }

    private func bound(_ binding: TriggerBinding<ActionValue>) -> some View {
        LabeledContent("Bound to") {
            Button(binding.outputs.first?.action.title ?? String(localized: "Consumed")) { session.navigation.present(.binding(binding.id)) }.buttonStyle(.link).help("Edit binding")
        }.modifier(Theme.panel.menu.row)
    }

    private func hasFineSteps(_ response: PointerResponse) -> Bool {
        let hardware = response.hardware
        return subject == .thumb
            ? hardware.thumbwheel.map { wheel in wheel.divertedCountsPerTurn > wheel.nativeCountsPerTurn } == true
            : (response.measured.subdivision?.countsPerStep ?? hardware.wheel.map { wheel in Double(wheel.multiplier) } ?? 0) > 1
    }

    @ContentBuilder private func timing(_ editor: PointerEditor, isBound: Bool) -> some View {
        let showsFineSteps = explicitOnly || editor.usesCustom && reading.map { reading in hasFineSteps(reading.response) } == true
        showsFineSteps ? toggle("Fine steps", editor.responseField(\.usesFineSteps, fallback: false, observed: false)) : nil
        explicitOnly || editor.usesCustom ? timed(editor, isBound: isBound) : nil
    }

    @ContentBuilder private func glide(_ editor: PointerEditor) -> some View {
        switch editor.responseValue(\.duration) {
        case nil where editor.usesCustom && !explicitOnly:
            editor.responseField(\.duration, fallback: .zero).map { glide in
                LabeledContent("Inertia") {
                    Text("System").foregroundStyle(.secondary)
                    Button("Turn Off") {
                        glide.edit.set(.zero)
                        glide.notify(PointerNotice(title: "Inertia", fraction: 0))
                    }.buttonStyle(.link)
                }.help("Scroll with two fingers and lift to measure inertia, or turn it off to set a custom duration.").modifier(Theme.panel.menu.row)
            }
        case .some, nil: editor.usesCustom || explicitOnly ? timed(editor, isBound: false) : nil
        }
    }

    @ContentBuilder private func timed(_ editor: PointerEditor, isBound: Bool) -> some View {
        switch Result(catching: { () throws(PointerError) in try editor.timing() }) {
        case .success(let plot?):
            chart(plot, isBound: isBound)
            bars(plot)
        case .success(nil): EmptyView()
        case .failure(let error): Text(error.localizedDescription).modifier(RowMetrics.detail)
        }
    }

    @ContentBuilder private func release(_ editor: PointerEditor, plot: ResponsePlot?) -> some View {
        switch plot?.bar(.release) ?? editor.release() {
        case let release?: bar(release)
        case nil:
            saved("Release", editor.field(\.hardware.release)) { threshold in
                switch threshold {
                case .quarterTurnsPerSecond(let quarters): Text("\(quarters) quarter turns/s")
                case .never: Text("Never")
                }
            }
        }
    }

    @ContentBuilder private func direction(_ editor: PointerEditor) -> some View {
        let (follows, opposes): (LocalizedStringResource, LocalizedStringResource) =
            subject == .padScroll ? ("Content follows the fingers", "Content moves against the fingers") : ("Content follows the wheel", "Content moves against the wheel")
        switch editor.responseField(\.direction) {
        case let field?:
            let isNatural = field.edit.value == .natural
            LabeledContent("Direction") {
                Button(isNatural ? follows : opposes) { field.edit.set(isNatural ? .reversed : .natural) }.buttonStyle(.plain).accessibilityLabel("Direction").accessibilityValue(
                    isNatural ? Text("Natural") : Text("Reversed"))
            }.pointerRow(field)
        case nil where !explicitOnly:
            LabeledContent("Direction") {
                Menu("System") {
                    Button(follows) { editor.responseField(\.direction, fallback: .natural)?.edit.set(.natural) }
                    Button(opposes) { editor.responseField(\.direction, fallback: .reversed)?.edit.set(.reversed) }
                }.help("Scroll to read the current direction or choose one for this device.")
            }.modifier(Theme.panel.menu.row)
        case nil: EmptyView()
        }
    }

    // --- [CLICKS]

    private func threshold(_ title: LocalizedStringResource, _ field: PointerField<TrackpadSettings.Click>) -> some View {
        Picker(title, selection: Binding(get: { field.edit.value }, set: field.select)) { ForEach(TrackpadSettings.Click.allCases, id: \.self) { level in Text(level.title).tag(level) } }.pickerStyle(
            .segmented
        ).pointerRow(field, reset: field.resetClick)
    }

    @ContentBuilder private func click(_ editor: PointerEditor) -> some View {
        let force = editor.field(\.trackpad.usesForceClick)
        let second = editor.field(\.trackpad.secondClick, fallback: editor.value(\.trackpad.click))
        switch editor.field(\.trackpad.click) {
        case let click?:
            explicitOnly
                ? nil
                : reading?.presses.map { presses in PressureChart(presses: presses, click: click, second: second ?? click, usesForceClick: force?.edit.value == true, width: width, cache: cache) }
            threshold("Click", click)
        case nil: explicitOnly || reading?.observed.trackpad.usesTapToClick != nil ? nil : notice("Click pressure is unavailable for this trackpad.")
        }
        toggle("Force Click", force)
        second.map { threshold("Force Click threshold", $0) }
        toggle("Haptic detents", editor.field(\.trackpad.actuatesDetents))
        toggle("Tap to click", editor.tapping)
        editor.dragging.map { field in
            Picker("Dragging", selection: field.edit.binding) {
                ForEach(TrackpadSettings.Dragging.allCases.filter { gesture in gesture != .threeFingerDrag || explicitOnly || reading?.trackpad?.live.supportsThreeFingerDrag == true }, id: \.self) {
                    gesture in Text(gesture.title).tag(gesture)
                }
            }.pointerRow(field)
        }
        explicitOnly || reading?.observed.trackpad.usesSilentClick != nil ? toggle("Quiet Click", editor.field(\.trackpad.usesSilentClick)) : nil
    }

    // --- [CHARTS]

    @ContentBuilder private func chart(_ plot: ResponsePlot, isBound: Bool) -> some View {
        explicitOnly || plot.needsMotion && plot.handles.isEmpty
            ? nil : ResponseChart(plot: plot, entry: $entry, highlight: $hover, selected: $selection, active: activity(plot.bars)).opacity(isBound ? disabledOpacity : 1).disabled(isBound)
        explicitOnly || !plot.needsMotion ? nil : subject.spec.response.map { response in notice(response.missing) }
    }

    @ContentBuilder private func bars(_ plot: ResponsePlot) -> some View {
        ForEach(plot.bars.filter { bar in ![.sensor, .release, .rollOff].contains(bar.id) }) { item in bar(item) }
        plot.rise.map { field in
            Picker("Rise", selection: field.edit.binding) {
                Text("Early").tag(CurveCalibration.Rise.parabolic)
                Text("Mid").tag(CurveCalibration.Rise.cubic)
                Text("Late").tag(CurveCalibration.Rise.quartic)
            }.pickerStyle(.segmented).pointerRow(field, detail: "Late keeps small movements closer to their starting speed.")
        }
        plot.bar(.rollOff).map(bar)
    }

    private func bar(_ bar: PointerBar) -> some View {
        let active = activity([bar])
        return bar.slider(focus: $entry, active: active).theme { theme in
            let focused = active.wrappedValue ?? hover ?? entry ?? selection
            let isEmphasized = focused == bar.id || subject.spec.kind == .mouse && focused == .knee && bar.id == .acceleration
            theme.slider.layout = .centered(showsTicks: bar.ticks)
            theme.slider.fillColor = isEmphasized ? .accent : .highlight
        }.onHoverIntent(bar.id, tracking: $hover).pointerRow(bar.field, slider: true, detail: bar.id.description(for: subject).detail)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HUDRequest {
    fileprivate init(_ notice: PointerNotice, for subject: PointerSubject) {
        let (heading, title) = (String(localized: subject.spec.heading), String(localized: notice.title))
        self.init(.meter(String(localized: "\(heading) · \(title)"), notice.fraction, subject.spec.kind.symbol), event: .value)
    }
}
