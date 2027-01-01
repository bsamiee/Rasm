internal import Foundation
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct VisualIndicatorsView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme
    @State private var showsEvents = false
    @State private var showsApps = false

    var body: some View {
        @Bindable var store = session.store
        let settings = $store.preferences.indicators
        VStack(spacing: theme.spacing.section) {
            PanelSection {
                Picker("Size", selection: settings.large) {
                    Text("Large").tag(true)
                    Text("Small").tag(false)
                }.panelRow().help("Short events always use the small size.")
                LabeledContent("Position") { TabRow("Position", IndicatorSettings.Position.allCases, selection: settings.position) { PickerOption(String(localized: $0.title)) }.buttonSizing(.fitted) }
                    .panelRow()
                Toggle("In the notch", isOn: settings.notch).panelRow()
            }
            PanelSection {
                Toggle("Glass", isOn: settings.glass).panelRow()
                Toggle("Larger battery numbers", isOn: settings.largeNumbers).panelRow()
                Toggle("Reduce transparency", isOn: settings.reduceTransparency).panelRow()
                Toggle("Reduce motion", isOn: settings.reduceMotion).panelRow()
            }
            events(settings)
            PanelSection {
                ValueSlider("Stays for", value: settings.seconds.real, scale: .init(in: IndicatorSettings.duration, step: 1), unit: Text("s")).panelRow()
                Toggle("Closes when playback starts", isOn: settings.closesOnPlayback).panelRow()
                Toggle("Closes if not used", isOn: settings.closesIfUnused).panelRow().help("Dismisses the Connect button after ten seconds.")
                Toggle("Hidden while the Mac is locked", isOn: settings.hidesWhenLocked).panelRow()
                Toggle("Replaces the system’s volume display", isOn: settings.replacesVolume).panelRow().help("Handles volume and brightness keys on supported devices.")
            }
            alerts(settings)
            playback(settings)
            PanelSection {
                Toggle("Nearby devices alone", isOn: settings.nearbyOnly).panelRow()
                Toggle("Control with an empty case", isOn: settings.allowsEmptyCase).panelRow()
            }
            PanelSection { Toggle("AppleScript", isOn: settings.appleScript).panelRow().help("Allow scripts to read and change settings.") }
        }
    }

    private func events(_ settings: Binding<IndicatorSettings>) -> some View {
        let events = IndicatorSettings.Event.allCases
        let selected = events.count(where: settings.wrappedValue.includes)
        return PanelSection {
            DisclosureGroup(isExpanded: $showsEvents) {
                ForEach(events, id: \.self) { event in
                    let forced = settings.wrappedValue.requires(event)
                    HStack {
                        Text(event.title)
                        Spacer()
                        Button("Show it now", systemImage: "eye") { session.indicators.preview(event) }.labelStyle(.iconOnly).buttonStyle(.plain).help("Show it now").accessibilityLabel(
                            Text("Preview \(String(localized: event.title))"))
                        Toggle(event.title, isOn: forced ? .constant(true) : settings.events[contains: event]).labelsHidden().disabled(forced)
                    }.panelRow(.detail)
                }
            } label: {
                LabeledContent("Shows when") { Text("\(selected) of \(events.count)").monospacedDigit().foregroundStyle(.secondary) }
            }.panelRow()
        }
    }

    private func alerts(_ settings: Binding<IndicatorSettings>) -> some View {
        let preferences = settings.wrappedValue
        let needsGrant = !session.access.notifications && (preferences.alert == .notification || preferences.charged || preferences.firmware)
        return PanelSection("Battery alerts") {
            LabeledContent("Style") { TabRow("Style", IndicatorSettings.Alert.allCases, selection: settings.alert) { PickerOption(String(localized: $0.title)) }.buttonSizing(.fitted) }.panelRow()
            Picker("Sound", selection: settings.sound) {
                Text("None").tag(IndicatorSettings.Sound?.none)
                ForEach(IndicatorSettings.Sound.allCases, id: \.self) { sound in Text(verbatim: sound.rawValue).tag(sound) }
            }.panelRow()
            Toggle("When charged", isOn: settings.charged).panelRow()
            Toggle("Firmware notices", isOn: settings.firmware).panelRow()
            needsGrant ? Button("Allow notifications in Settings", systemImage: "exclamationmark.triangle") { session.navigation.show(.settings) }.panelRow(.detail) : nil
        }
    }

    private func playback(_ settings: Binding<IndicatorSettings>) -> some View {
        let apps = session.playback.sources
        let enabled = apps.count { settings.wrappedValue[shows: $0] }
        return PanelSection("Now Playing") {
            Toggle("Shows the track", isOn: settings.showsTrack).panelRow()
            Toggle("Over the app that is playing", isOn: settings.showsOverPlayer).panelRow()
            Picker("Style", selection: settings.largeTrack) {
                Text("Compact").tag(false)
                Text("Large").tag(true)
            }.panelRow()
            ValueSlider("Stays for", value: settings.trackSeconds.real, scale: .init(in: IndicatorSettings.trackDuration, step: 1), unit: Text("s")).panelRow()
            Picker("Skip by", selection: settings.interval) { ForEach(IndicatorSettings.Skip.allCases, id: \.self) { interval in Text("\(interval.rawValue) s").tag(interval) } }.panelRow()
            Toggle("Artwork depth", isOn: settings.artworkDepth).panelRow()
            DisclosureGroup(isExpanded: $showsApps) {
                ForEach(apps, id: \.self) { identifier in
                    HStack {
                        Toggle(isOn: settings[shows: identifier]) { ApplicationLabel(bundleID: identifier) }
                        if settings.wrappedValue[shows: identifier], session.playback.requiresApproval(identifier) { AsyncActionButton("Allow") { await session.playback.authorize(identifier) } }
                    }.panelRow(.detail)
                }
            } label: {
                LabeledContent("Apps") { Text("\(enabled) of \(apps.count)").monospacedDigit().foregroundStyle(.secondary) }
            }.panelRow()
        }
    }
}
