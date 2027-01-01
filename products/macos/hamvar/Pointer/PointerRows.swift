internal import Canvas
internal import Color
internal import Foundation
internal import HIDDevices
internal import InputMapping
internal import Interface
internal import Pointer
internal import SwiftUI
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

struct PointerRows: View {
    let subject: PointerSubject
    let reading: Motion.Reading?
    let scope: Profiles.Scope
    let application: String?
    let explicitOnly: Bool
    let live: Bool
    let width: CGFloat
    let openWheel: (Device.ID) -> Void

    @State private var cache = ResponsePlot.Cache()
    @Environment(\.chartStyle.marks) private var marks
    @Environment(\.hairlineWidth) private var hairline

    @Environment(Session.self) private var session
    @Edited private var profiles: Profiles

    @FocusState private var entry: PointerBar.Parameter?
    @State private var hover: PointerBar.Parameter?
    @State private var selection: PointerBar.Parameter?
    @State private var held: (parameter: PointerBar.Parameter, reading: Motion.Reading?, previous: Double, ratio: Double?)?

    init(
        subject: PointerSubject, reading: Motion.Reading?, store: SettingsStore, scope: Profiles.Scope, application: String?, explicitOnly: Bool, live: Bool, width: CGFloat,
        openWheel: @escaping (Device.ID) -> Void
    ) {
        (self.subject, self.reading, self.scope, self.application, self.explicitOnly) = (subject, reading, scope, application, explicitOnly)
        (self.live, self.width) = (live, width)
        self.openWheel = openWheel
        @Bindable var settings = store
        _profiles = Edited($settings.preferences.profiles, onEditingChanged: store.editingChanged)
    }

    private func editor(bound: Bool) -> PointerEditor {
        let sampling = max(Double(hairline), marks.curveSegmentLength)
        let resolution = explicitOnly ? 0 : Int((Double(width) / sampling).rounded(.up))
        let send: (@MainActor (LocalizedStringResource, Double) -> Void)? = live && reading != nil && !bound ? indicate : nil
        let unit = held?.reading ?? reading
        return PointerEditor(
            subject: subject, reading: unit, profiles: $profiles, scope: scope, application: application, explicitOnly: explicitOnly, cache: cache, resolution: resolution, indicate: send,
            report: { error in session.report(error) })
    }

    private func indicate(_ title: LocalizedStringResource, fraction: Double) {
        let name = String(localized: "\(String(localized: subject.heading)) · \(String(localized: title))")
        session.indicators.value(name, fraction: fraction, symbol: subject.kind.symbol)
    }

    private func activity(_ bars: [PointerBar]) -> Binding<PointerBar.Parameter?> {
        Binding(
            get: { held?.parameter },
            set: { parameter in
                switch parameter {
                case let id?:
                    let ratio = id == .knee ? bars.first { $0.id == .acceleration }?.field.edit.value : nil
                    held = bars.first { $0.id == id }.map { ($0.id, reading, $0.field.edit.value, ratio) }
                case nil:
                    switch held.take() {
                    case let last?:
                        let bar = bars.first { $0.id == last.parameter }
                        switch last.ratio {
                        case let ratio? where bar?.field.edit.value == last.previous: bars.first { $0.id == .acceleration }?.indicateChange(from: ratio)
                        default: bar?.indicateChange(from: last.previous)
                        }
                    case nil: break
                    }
                }
            })
    }

    private var binding: InputBinding<ActionValue>? {
        switch (subject, reading) {
        case (.thumb, let unit?) where !explicitOnly:
            let axis: InputAxis = unit.thumb == nil ? .horizontal : .thumb
            let match = session.input.binding(for: .wheel(axis), device: unit.id)
            return match?.disposition == .pass ? nil : match
        default: return nil
        }
    }

    var body: some View {
        let bound = binding
        let editor = self.editor(bound: bound != nil)
        switch subject {
        case .click: click(editor)
        case .thumb where !explicitOnly && reading?.thumb == nil && reading?.thumbRates.maximum == nil: unavailable
        default:
            switch Result(catching: { () throws(PointerError) in try editor.response() }) {
            case .success(let plot):
                plot.map { chart($0, bound: bound != nil) }
                controls(editor, plot: plot, bound: bound)
            case .failure(let error):
                switch error {
                case _ where explicitOnly: EmptyView()
                case .missingInterval: unavailable
                case .missingDensity: Text("Display or sensor measurements unavailable").foregroundStyle(.secondary).panelRow(.detail)
                case .unsupportedDomain: Text("The device does not report this curve.").foregroundStyle(.secondary).panelRow(.detail)
                default: Text(error.localizedDescription).foregroundStyle(.secondary).panelRow(.detail)
                }
                controls(editor, plot: nil, bound: bound)
            }
        }
        explicitOnly ? nil : reading?.failure.map { Text(verbatim: $0).textRole(.caption).foregroundStyle(.theme(.info)).panelRow(.detail) }
    }

    @ContentBuilder private func controls(_ editor: PointerEditor, plot: ResponsePlot?, bound: InputBinding<ActionValue>?) -> some View {
        subject.path.flatMap { editor.field($0) }.map { field in
            Picker("Curve", selection: field.binding) {
                Text("System").tag(PointerSettings.Path.system)
                Text("Custom").tag(PointerSettings.Path.custom).disabled(editor.thumb && reading?.thumb == nil && !explicitOnly)
            }.pickerStyle(.segmented).pointerRow(field)
        }
        let wheel = subject == .wheel || subject == .thumb
        if editor.usesCustom, wheel, !explicitOnly, !editor.thumb || reading?.thumb != nil { LabeledContent("Route") { editor.posted ? Text("Posted by Hamvar") : Text("System filter") }.panelRow() }
        plot.map(bars)
        let showSystem = !editor.usesCustom || explicitOnly
        let showCustom = editor.usesCustom || explicitOnly
        let rawSpeed = explicitOnly || showSystem && plot?.bars.contains(where: { $0.id == .speed }) != true
        rawSpeed ? fallback(editor) : nil
        explicitOnly ? savedCurve(editor) : nil
        switch subject {
        case .tracking:
            showSystem ? toggle("Acceleration", editor.field(\.acceleration)) : nil
            switch plot?.bars.first(where: { $0.id == .sensor }) ?? editor.sensor() {
            case let sensor?: bar(sensor)
            case nil: saved("Sensor", editor.field(\.dpi)) { Text("\($0) dpi") }
            }
            editor.field(\.axes, fallback: .init(scale: SIMD2(repeating: 1), swap: false)).map { field in
                DisclosureGroup("Axes") {
                    Toggle("Swap horizontal and vertical", isOn: field.edit.part(\.swap).binding)
                    HStack {
                        LabeledContent("Horizontal") { NumberField("Horizontal", value: field.edit.part(\.scale.x)) }
                        LabeledContent("Vertical") { NumberField("Vertical", value: field.edit.part(\.scale.y)) }
                    }.monospacedDigit().help("Use negative values to reverse the corresponding axis.")
                }.pointerRow(field)
            }
        case .padTracking: explicitOnly || reading?.observed.withMouse != nil ? toggle("Use trackpad with a mouse", editor.field(\.withMouse)) : nil
        case .wheel, .thumb:
            if editor.sharesWheel, !explicitOnly, let unit = reading?.id {
                LabeledContent("Speed") { Button("Follows Scroll Wheel") { openWheel(unit) }.buttonStyle(.link).help("Edit the shared scroll curve") }.panelRow()
            }
            let supportsPosting = editor.thumb ? reading?.thumb != nil : reading?.wheel != nil
            let supportsFine =
                editor.thumb ? reading?.thumb.map { $0.divertedCountsPerTurn > $0.nativeCountsPerTurn } == true : (reading?.fineStepsPerNotch ?? reading?.wheel.map { Double($0.multiplier) } ?? 0) > 1
            showCustom && (explicitOnly || supportsFine) ? toggle("Fine steps", editor.field(editor.thumb ? \.thumbFineSteps : \.fineSteps, fallback: false, observed: false)) : nil
            showCustom && (explicitOnly || supportsPosting) ? timing(editor, bound: bound != nil) : nil
            direction(editor, key: editor.thumb ? \.thumbDirection : \.wheelDirection)
            switch subject == .wheel ? plot?.bars.first(where: { $0.id == .release }) ?? editor.release() : nil {
            case let release?: bar(release)
            case nil where subject == .wheel: saved("Release", editor.field(\.release)) { $0 == .max ? Text("Never") : Text("\($0) quarter turns/s") }
            default: EmptyView()
            }
            bound.map { binding in
                LabeledContent("Bound to") {
                    Button(binding.outputs.first?.action.title ?? String(localized: "Consumed")) { session.navigation.present(.binding(binding.id)) }.buttonStyle(.link).help("Edit binding")
                }.panelRow()
            }
        case .padScroll:
            showSystem ? toggle("Inertia", editor.field(\.inertia)) : nil
            switch editor.value(\.glide) {
            case nil where editor.usesCustom && !explicitOnly:
                editor.field(\.glide, fallback: .zero).map { glide in
                    LabeledContent("Inertia") {
                        Text("System").foregroundStyle(.secondary)
                        Button("Turn Off") {
                            glide.edit.set(.zero)
                            glide.indicate?("Inertia", 0)
                        }.buttonStyle(.link)
                    }.help("Scroll with two fingers and lift to measure inertia, or turn it off to set a custom duration.").panelRow()
                }
            default: showCustom ? timing(editor) : nil
            }
            direction(editor, key: \.padDirection)
        case .click: EmptyView()
        }
    }

    private var unavailable: some View {
        let message: LocalizedStringResource =
            switch subject {
            case .tracking, .padTracking: "Move the pointer to measure its speed."
            case .wheel: "Spin the scroll wheel to measure its speed."
            case .thumb where reading?.thumb == nil && reading?.thumbRates.maximum == nil: "Turn a horizontal wheel to measure its response."
            case .thumb: "Spin the horizontal wheel to measure its speed."
            case .padScroll: "Scroll with two fingers to measure speed."
            case .click: "Click pressure is unavailable for this trackpad."
            }
        return Text(message).textRole(.caption).foregroundStyle(.secondary).panelRow(.detail)
    }

    // --- [CONTROLS]

    private func saved<Value>(_ name: LocalizedStringResource, _ field: PointerField<Value>?, content: (Value) -> Text) -> some View {
        field.map { field in
            let value = content(field.edit.value)
            return LabeledContent(name) {
                value.foregroundStyle(.secondary)
                Button("Remove", action: field.reset).buttonStyle(.plain)
            }.pointerRow(field)
        }
    }

    @ContentBuilder private func savedCurve(_ editor: PointerEditor) -> some View {
        switch subject {
        case .tracking, .wheel, .thumb:
            let key: WritableKeyPath<PointerSettings, CurveCalibration.Request?> = subject == .tracking ? \.trackingCurve : subject == .wheel ? \.wheelCurve : \.thumbCurve
            saved("Custom curve", editor.field(key)) { request in
                let low = request.low.formatted(.number.precision(.fractionLength(0...2)))
                let ratio = request.ratio.formatted(.number.precision(.fractionLength(0...2)))
                return Text("\(low) × \(ratio)")
            }
        case .padTracking, .padScroll: saved("Custom curve", editor.field(subject == .padTracking ? \.padTrackingCurve : \.padScrollCurve)) { _ in Text("Saved") }
        case .click: EmptyView()
        }
    }

    @ContentBuilder private func fallback(_ editor: PointerEditor) -> some View {
        switch subject.speed.flatMap({ editor.field($0) }) {
        case let field? where (explicitOnly ? !editor.thumb : !editor.sharesWheel):
            let tracking = subject == .tracking || subject == .padTracking
            let source: PointerFilter.Subject = tracking ? .tracking : .scrolling
            let stops = source.systemStops(for: subject.trackpad ? .trackpad : .mouse)
            NumericScale.choices(stops, position: .linear).map { scale in bar(PointerBar(id: .systemSpeed, field: field, scale: scale, digits: 4, ticks: true)) }
        default: EmptyView()
        }
    }

    private func toggle(_ name: LocalizedStringResource, _ field: PointerField<Bool>?) -> some View { field.map { Toggle(name, isOn: $0.binding).pointerRow($0) } }

    @ContentBuilder private func direction(_ editor: PointerEditor, key: WritableKeyPath<PointerSettings, PointerSettings.Direction?>) -> some View {
        let follows: LocalizedStringResource = subject == .padScroll ? "Content follows the fingers" : "Content follows the wheel"
        let opposes: LocalizedStringResource = subject == .padScroll ? "Content moves against the fingers" : "Content moves against the wheel"
        switch editor.field(key) {
        case let field?:
            let natural = field.edit.value == .natural
            LabeledContent("Direction") {
                Button(natural ? follows : opposes) { field.edit.set(natural ? .reversed : .natural) }.buttonStyle(.plain).accessibilityLabel("Direction").accessibilityValue(
                    natural ? Text("Natural") : Text("Reversed"))
            }.pointerRow(field)
        case nil where !explicitOnly:
            LabeledContent("Direction") {
                Menu("System") {
                    Button(follows) { editor.field(key, fallback: .natural)?.edit.set(.natural) }
                    Button(opposes) { editor.field(key, fallback: .reversed)?.edit.set(.reversed) }
                }.help("Scroll to read the current direction or choose one for this device.")
            }.panelRow()
        case nil: EmptyView()
        }
    }

    @ContentBuilder private func click(_ editor: PointerEditor) -> some View {
        let force = editor.field(\.forceClick)
        switch editor.field(\.click) {
        case let click?:
            explicitOnly ? nil : reading.map { PressureChart(reading: $0, click: click, forceClick: force?.edit.value == true, width: width, cache: cache) }
            Picker("Click", selection: Binding(get: { click.edit.value }, set: click.select)) { ForEach(TrackpadSettings.Click.allCases, id: \.self) { level in Text(level.label).tag(level) } }
                .pickerStyle(.segmented).pointerRow(click, reset: click.resetClick)
        case nil: explicitOnly || reading?.observed.tapToClick != nil ? nil : unavailable
        }
        toggle("Force Click", force)
        toggle("Tap to click", editor.tapping)
        editor.dragging.map { field in
            Picker("Dragging", selection: field.binding) {
                Text("Hold the click").tag(TrackpadSettings.Dragging.hold)
                Text("Double tap").tag(TrackpadSettings.Dragging.doubleTap)
                Text("Double tap with lock").tag(TrackpadSettings.Dragging.lock)
                if explicitOnly || reading?.supportsThreeFingerDrag == true { Text("Three fingers").tag(TrackpadSettings.Dragging.threeFingers) }
            }.pointerRow(field)
        }
        explicitOnly || reading?.observed.quietClick != nil ? toggle("Quiet Click", editor.field(\.quietClick)) : nil
    }

    // --- [CHARTS]

    @ContentBuilder private func chart(_ plot: ResponsePlot, bound: Bool) -> some View {
        if !explicitOnly {
            if !plot.needsMotion || !plot.handles.isEmpty {
                ResponseChart(plot: plot, entry: $entry, highlight: $hover, selected: $selection, active: activity(plot.bars)).opacity(bound ? 0.35 : 1).disabled(bound)
            }
            plot.needsMotion ? unavailable : nil
        }
    }

    @ContentBuilder private func timing(_ editor: PointerEditor, bound: Bool = false) -> some View {
        switch Result(catching: { () throws(PointerError) in try editor.timing() }) {
        case .success(let plot?):
            chart(plot, bound: bound)
            bars(plot)
        case .success(nil): EmptyView()
        case .failure(let error): Text(error.localizedDescription).panelRow(.detail)
        }
    }

    @ContentBuilder private func bars(_ plot: ResponsePlot) -> some View {
        ForEach(plot.bars.filter { ![.sensor, .release, .rollOff].contains($0.id) }) { bar($0) }
        plot.rise.map { field in
            Picker("Rise", selection: field.binding) {
                Text("Early").tag(CurveCalibration.Rise.parabolic)
                Text("Mid").tag(CurveCalibration.Rise.cubic)
                Text("Late").tag(CurveCalibration.Rise.quartic)
            }.pickerStyle(.segmented).pointerRow(field, detail: "Late keeps small movements closer to their starting speed.")
        }
        plot.bars.first { $0.id == .rollOff }.map(bar)
    }

    private func bar(_ bar: PointerBar) -> some View {
        let active = activity([bar])
        let detail: LocalizedStringResource =
            switch bar.id {
            case .speed where subject == .wheel || subject == .thumb: "How far one step moves the page at your usual turning speed."
            case .speed: "Drag the speed point vertically to change how far movement travels on screen."
            case .systemSpeed: "System setting before calibration. Move or scroll to measure its effect."
            case .distance: "How far one step moves the page when you turn the wheel slowly."
            case .acceleration where subject.trackpad: "Gain at your usual finger speed compared with the slowest movement."
            case .acceleration: "How much the response grows between slow movement and the knee."
            case .knee: "The speed where the response starts to level out."
            case .rollOff: "Above this speed the response starts to fall."
            case .sensor: "Counts per inch. Drag the reading floor to change the sensor resolution."
            case .release: "How fast you need to turn the wheel before it spins freely."
            case .duration: "Time to finish scrolling one step. Off delivers the entire step at once."
            case .easing: "How much of a step arrives in the first half of its duration."
            case .inertia: "Time for scrolling to slow to one third of its speed after you lift your fingers."
            }
        return bar.slider(focus: $entry, active: active).theme { theme in
            let focused = active.wrappedValue ?? hover ?? entry ?? selection
            let emphasized = focused == bar.id || !subject.trackpad && focused == .knee && bar.id == .acceleration
            theme.slider.layout = .centered(showsTicks: bar.ticks)
            theme.slider.fillColor = emphasized ? .accent : .highlight
        }.onHoverIntent(bar.id, tracking: $hover).pointerRow(bar.field, slider: true, detail: detail)
    }
}
