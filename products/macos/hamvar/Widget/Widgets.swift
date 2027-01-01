internal import AppIntents
internal import Foundation
internal import HamvarIntents
public import SwiftUI
internal import WidgetKit
private import _AppIntents_SwiftUI
private import os

// --- [CONFIGURATIONS] ------------------------------------------------------------------

protocol Selection: WidgetConfigurationIntent {
    static var kind: Snapshot.Kind { get }
    static var purpose: LocalizedStringResource { get }
    func content(_ snapshot: Snapshot) -> Entry.Content
}

extension Batteries: Selection {
    static let kind = Snapshot.Kind.batteries
    static let purpose: LocalizedStringResource = "See charge levels for your devices."

    func content(_ snapshot: Snapshot) -> Entry.Content {
        let available = snapshot.devices.filter { $0.summary != nil }
        let selected = devices ?? []
        let byID = Dictionary(available.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return .batteries(selected.isEmpty ? available : selected.compactMap { byID[$0.id] })
    }
}

extension SelectedDevice: Selection {
    static let kind = Snapshot.Kind.device
    static let purpose: LocalizedStringResource = "Check a device’s battery and change its settings."

    func content(_ snapshot: Snapshot) -> Entry.Content {
        switch device {
        case let device?: .device(snapshot.devices.first { $0.id == device.id })
        case nil: .device(snapshot.devices.first { !$0.controls.isEmpty || $0.canToggleConnection } ?? snapshot.devices.first)
        }
    }
}

struct NowPlaying: Selection {
    static let kind = Snapshot.Kind.nowPlaying
    static let title: LocalizedStringResource = "Now Playing"
    static let purpose: LocalizedStringResource = "See and control what’s playing."
    @Parameter(title: "Show Artwork", default: true) var artwork: Bool

    func content(_ snapshot: Snapshot) -> Entry.Content { .playing(snapshot.track, artwork: artwork) }
}

// --- [TIMELINES] -----------------------------------------------------------------------

struct Entry: TimelineEntry, Sendable {
    enum Content: Sendable {
        case batteries([Snapshot.Device])
        case device(Snapshot.Device?)
        case playing(Snapshot.Track?, artwork: Bool)
        case unavailable
    }

    let date: Date
    let content: Content
}

private struct Provider<Intent: Selection>: AppIntentTimelineProvider {
    func placeholder(in _: Context) -> Entry { Entry(date: .now, content: .unavailable) }

    func snapshot(for configuration: Intent, in context: Context) -> Entry {
        do { return Entry(date: .now, content: try Snapshot.read().map(configuration.content) ?? .unavailable) } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: Intent.kind.rawValue).error("Unable to read widget data: \(error.localizedDescription)")
            return placeholder(in: context)
        }
    }

    func timeline(for configuration: Intent, in context: Context) -> Timeline<Entry> { Timeline(entries: [snapshot(for: configuration, in: context)], policy: .never) }
}

private struct Content: View {
    let entry: Entry

    var body: some View {
        Group {
            switch entry.content {
            case .batteries([]): openPanel("No battery readings", symbol: "battery.0percent")
            case .batteries(let devices): BatteriesView(devices: devices)
            case .device(nil): openPanel("Device unavailable", symbol: "computermouse")
            case .device(let device?): DeviceView(device: device)
            case .playing(nil, _): openPanel("Not playing", symbol: "music.note")
            case .playing(let track?, let artwork): TrackView(track: track, artwork: artwork)
            case .unavailable: openPanel("Open Hamvar", symbol: "computermouse")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).containerBackground(.background, for: .widget)
    }

    private func openPanel(_ title: LocalizedStringResource, symbol: String) -> some View {
        Button(intent: ShowPanelIntent()) {
            VStack {
                Image(systemName: symbol).font(.title2).widgetAccentable()
                Text(title).font(.callout).multilineTextAlignment(.center)
            }
        }.buttonStyle(.plain).accessibilityHint("Opens the device panel")
    }
}

// --- [WIDGETS] -------------------------------------------------------------------------

private struct ConfiguredWidget<Intent: Selection>: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Intent.kind.rawValue, intent: Intent.self, provider: Provider<Intent>()) { entry in Content(entry: entry) }.configurationDisplayName(Intent.title).description(
            Intent.purpose
        ).supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge, .systemExtraLargePortrait])
    }
}

private struct PanelControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: String(describing: Self.self)) { ControlWidgetButton(action: ShowPanelIntent()) { Label("Hamvar", systemImage: "computermouse") } }.displayName("Hamvar")
            .description("Open the device panel.")
    }
}

public struct Widgets: WidgetBundle {
    public init() {}

    public var body: some Widget {
        ConfiguredWidget<Batteries>()
        ConfiguredWidget<SelectedDevice>()
        ConfiguredWidget<NowPlaying>()
        PanelControl()
    }
}
