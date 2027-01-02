private import Files
internal import Foundation
internal import HamvarIntents
internal import Interface
internal import NowPlaying
private import Privacy
private import PrivacyUI
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct VisualIndicatorsView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme
    @State private var sounds: [URL] = []

    var body: some View {
        @Bindable var store = session.settings
        let settings = $store.indicators
        let row = theme.menu.row
        VStack(spacing: theme.spacing.section) {
            PanelSection(rows: row) {
                Picker("Size", selection: settings.large) {
                    Text("Large").tag(true)
                    Text("Small").tag(false)
                }.help("Short events always use the small size.")
                tabs("Position", HUDSettings.Position.allCases, selection: settings.position, title: \.definition.title)
                Toggle("In the notch", isOn: settings.notch)
            }
            PanelSection(rows: row) {
                Toggle("Glass", isOn: settings.glass)
                Toggle("Larger battery numbers", isOn: settings.largeNumbers)
                Toggle("Reduce transparency", isOn: settings.reduceTransparency)
                Toggle("Reduce motion", isOn: settings.reduceMotion)
            }
            PanelSection(rows: row) { events(settings) }
            PanelSection(rows: row) {
                seconds(settings.seconds, in: HUDSettings.duration)
                Toggle("Closes when playback starts", isOn: settings.closesOnPlayback)
                Toggle("Closes if not used", isOn: settings.closesIfUnused).help("Dismisses the Connect button after \(theme.motion.interactionTimeout.formatted(.units(allowed: [.seconds]))).")
                Toggle("Hidden while the Mac is locked", isOn: settings.hidesWhenLocked)
                Toggle("Replaces the system’s volume display", isOn: settings.replacesVolume).help("Handles volume and brightness keys on supported devices.")
            }
            PanelSection("Battery alerts", rows: row) { alerts(settings) }.task { do { sounds = try await HUDSettings.sounds() } catch { session.report(error) } }
            PanelSection("Now Playing", rows: row) { playback(settings) }
            PanelSection(rows: row) {
                Toggle("Nearby devices alone", isOn: settings.nearbyOnly)
                Toggle("Control with an empty case", isOn: settings.allowsEmptyCase)
            }
        }
    }

    private func tabs<Choice: Identifiable & Sendable>(
        _ title: LocalizedStringResource, _ choices: [Choice], selection: Binding<Choice>, title name: @escaping (Choice) -> LocalizedStringResource
    ) -> some View where Choice.ID == Choice {
        LabeledContent {
            TabRow(title, choices, selection: .init(selection)) { PickerOption(String(localized: name($0))) }.buttonSizing(.fitted)
        } label: {
            Text(title)
        }
    }

    private func seconds(_ selection: Binding<Int>, in range: ClosedRange<Double>) -> some View {
        ValueSlider("Stays for", selection: .value(selection.real), scale: .init(in: range, step: 1), unit: Text("s"))
    }

    private func disclosure(_ title: LocalizedStringResource, selected: Int, of count: Int, @ContentBuilder rows: () -> some View) -> some View {
        DisclosureGroup(content: rows) {
            LabeledContent {
                Text("\(selected) of \(count)").monospacedDigit().foregroundStyle(.secondary)
            } label: {
                Text(title)
            }
        }
    }

    private func events(_ settings: Binding<HUDSettings>) -> some View {
        let events = HUDSettings.Event.allCases
        return disclosure("Shows when", selected: events.count(where: settings.wrappedValue.includes), of: events.count) {
            ForEach(events, id: \.self) { event in
                let isRequired = settings.wrappedValue.requires(event)
                HStack {
                    Text(event.title)
                    Spacer()
                    Button("Show it now", systemImage: Theme.panel.symbols.reveal.name) { session.indicators.preview(event) }.labelStyle(.iconOnly).buttonStyle(.plain).help("Show it now")
                        .accessibilityLabel("Preview \(String(localized: event.title))")
                    Toggle(event.title, isOn: isRequired ? .constant(true) : settings.events[contains: event]).labelsHidden().disabled(isRequired)
                }.modifier(RowMetrics.detail)
            }
        }
    }

    @ViewBuilder private func alerts(_ settings: Binding<HUDSettings>) -> some View {
        let preferences = settings.wrappedValue
        let sendsNotices = preferences.alert == .notification || preferences.charged || preferences.firmware
        tabs("Style", HUDSettings.Alert.allCases, selection: settings.alert, title: \.title)
        Picker("Sound", selection: settings.sound) {
            Text("None").tag(URL?.none)
            ForEach(sounds, id: \.self) { sound in Text(verbatim: sound.deletingPathExtension().lastPathComponent).tag(sound) }
        }
        Toggle("When charged", isOn: settings.charged)
        Toggle("Firmware notices", isOn: settings.firmware)
        sendsNotices && session.access.permissions[.notifications()]?.allowsUse != true
            ? Button("Allow notifications in Settings", systemImage: Theme.panel.symbols.warning.name) { session.navigation.show(.settings) }.rowMetrics(.detail) : nil
    }

    @ViewBuilder private func playback(_ settings: Binding<HUDSettings>) -> some View {
        let player = session.playback
        Toggle("Shows the track", isOn: settings.showsTrack)
        Toggle("Over the app that is playing", isOn: settings.showsOverPlayer)
        Picker("Style", selection: settings.largeTrack) {
            Text("Compact").tag(false)
            Text("Large").tag(true)
        }
        seconds(settings.trackSeconds, in: HUDSettings.trackDuration)
        Picker("Skip by", selection: settings.interval) {
            ForEach(Snapshot.Track.Skip.allCases, id: \.self) { interval in Text(Duration.seconds(interval.rawValue), format: .units(allowed: [.seconds], width: .abbreviated)).tag(interval) }
        }
        Toggle("Artwork depth", isOn: settings.artworkDepth)
        disclosure("Apps", selected: player.sources.count { settings.wrappedValue[shows: $0.bundleIdentifier] }, of: player.sources.count) {
            ForEach(player.sources, id: \.self) { source in
                let isShown = settings[shows: source.bundleIdentifier]
                HStack {
                    Toggle(isOn: isShown) { ApplicationLabel(bundleID: source.bundleIdentifier) }
                    isShown.wrappedValue && player.requestable(source) != nil ? AsyncActionButton("Allow") { await player.authorize(source) } : nil
                }.modifier(RowMetrics.detail)
            }
        }
    }
}
