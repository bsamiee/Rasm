internal import AppIntents
internal import Foundation
internal import HamvarIntents
private import Logging
public import SwiftUI
internal import WidgetKit
private import _AppIntents_SwiftUI

extension WidgetFamily {
    @MainActor struct Presentation {
        let columns: Int?
        let capacity: Int
        let gauge: Level.Layout
        let stack: AnyLayout
        let showsTime: Bool
        let named: Bool
        let controls: (Int) -> Int
        let alignment: HorizontalAlignment
        let titleFont: Font
        let controlFont: Font
        let compact: Bool
        var showsSpacer: Bool { !compact }

        init(columns: Int? = nil, capacity: Int, gauge: Level.Layout, stack: AnyLayout, showsTime: Bool = true, named: Bool = false, controls: @escaping (Int) -> Int = { _ in .max }) {
            (self.columns, self.capacity, self.gauge, self.stack, self.showsTime, self.named, self.controls) = (columns, capacity, gauge, stack, showsTime, named, controls)
            (alignment, titleFont, controlFont, compact) = gauge == .icon ? (.center, .callout.weight(.semibold), .body, true) : (.leading, .headline, .title2, false)
        }
    }

    @MainActor var presentation: Presentation {
        let column = AnyLayout(VStackLayout())
        let row = AnyLayout(HStackLayout())
        return switch self {
        case .systemSmall: .init(columns: 2, capacity: 4, gauge: .icon, stack: column, showsTime: false, controls: { _ in 0 })
        case .systemMedium: .init(columns: 4, capacity: 4, gauge: .percent, stack: row, showsTime: false, controls: { $0 <= 1 ? 1 : 0 })
        case .systemLarge: .init(capacity: 6, gauge: .row, stack: column)
        case .systemExtraLarge: .init(capacity: 6, gauge: .labeled, stack: row, named: true)
        case .systemExtraLargePortrait: .init(capacity: 6, gauge: .row, stack: column, named: true)
        @unknown default: WidgetFamily.systemLarge.presentation
        }
    }
}

// --- [TYPES] ---------------------------------------------------------------------------

protocol Selection: WidgetConfigurationIntent {
    static var kind: Snapshot.Kind { get }
    static var purpose: LocalizedStringResource { get }
    func content(_ snapshot: Snapshot, size: CGSize) throws -> Entry.Content
}

extension Batteries: Selection {
    static let kind = Snapshot.Kind.batteries
    static let purpose: LocalizedStringResource = .init("See charge levels for your devices.", bundle: .module)

    func content(_ snapshot: Snapshot, size _: CGSize) -> Entry.Content {
        let available = snapshot.devices.filter { $0.summary != nil }
        let selected = devices ?? []
        let byID = Dictionary(available.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return .batteries(selected.isEmpty ? available : selected.compactMap { byID[$0.id] })
    }
}

extension SelectedDevice: Selection {
    static let kind = Snapshot.Kind.device
    static let purpose: LocalizedStringResource = .init("Check a device’s battery and change its settings.", bundle: .module)

    func content(_ snapshot: Snapshot, size _: CGSize) -> Entry.Content {
        switch device {
        case let device?: .device(snapshot.devices.first { $0.id == device.id })
        case nil: .device(snapshot.devices.first { !$0.controls.isEmpty || $0.connectionTarget != nil } ?? snapshot.devices.first)
        }
    }
}

struct NowPlaying: Selection {
    static let kind = Snapshot.Kind.nowPlaying
    static let title: LocalizedStringResource = .init("Now Playing", bundle: .module)
    static let purpose: LocalizedStringResource = .init("See and control what’s playing.", bundle: .module)
    @Parameter(title: .init("Show Artwork", bundle: .module), default: true) var showsArtwork: Bool

    func content(_ snapshot: Snapshot, size: CGSize) throws -> Entry.Content {
        try Snapshot.Track.coverSize(observing: showsArtwork ? size : nil)
        return .playing(snapshot.track, showsArtwork: showsArtwork)
    }
}

struct Entry: TimelineEntry, Sendable {
    enum Content: Sendable {
        case batteries([Snapshot.Device])
        case device(Snapshot.Device?)
        case playing(Snapshot.Track?, showsArtwork: Bool)
        case unavailable
    }

    let date: Date
    let content: Content
}

private struct Provider<Intent: Selection>: AppIntentTimelineProvider {
    func placeholder(in _: Context) -> Entry { Entry(date: .now, content: .unavailable) }

    func snapshot(for configuration: Intent, in context: Context) -> Entry { entries(for: configuration, in: context).current }

    func timeline(for configuration: Intent, in context: Context) -> Timeline<Entry> {
        let (current, expired) = entries(for: configuration, in: context)
        return Timeline(entries: [current, expired].compactMap(\.self), policy: expired.map { .after($0.date) } ?? .never)
    }

    private func entries(for configuration: Intent, in context: Context) -> (current: Entry, expired: Entry?) {
        let now = Date.now
        do {
            let snapshot = try Snapshot.read(at: now)
            let current = try snapshot.map { try configuration.content($0, size: context.displaySize) } ?? .unavailable
            let expired = try snapshot.flatMap { value in try value.validity.map { interval in Entry(date: interval.end, content: try configuration.content(value.retired, size: context.displaySize)) }
            }
            return (Entry(date: now, content: current), expired)
        } catch {
            Logger.current.error("Unable to load the widget", error: error)
            return (placeholder(in: context), nil)
        }
    }
}

private struct Content: View {
    let entry: Entry

    var body: some View {
        Group {
            switch entry.content {
            case .batteries([]): openPanel(.init("No battery readings", bundle: .module), symbol: "battery.0percent")
            case .batteries(let devices): BatteriesView(devices: devices)
            case .device(nil): openPanel(.init("Device unavailable", bundle: .module), symbol: Snapshot.appSymbol)
            case .device(let device?): DeviceView(device: device)
            case .playing(nil, _): openPanel(.init("Not playing", bundle: .module), symbol: "music.note")
            case .playing(let track?, let showsArtwork): TrackView(track: track, showsArtwork: showsArtwork)
            case .unavailable: openPanel(.init("Show Panel", bundle: .module), symbol: Snapshot.appSymbol)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).containerBackground(.background, for: .widget)
    }

    private func openPanel(_ title: LocalizedStringResource, symbol: String) -> some View {
        Button(intent: ShowPanelIntent()) {
            VStack {
                Image(systemName: symbol).font(.title2).widgetAccentable()
                Text(title).font(.callout).multilineTextAlignment(.center)
            }
        }.buttonStyle(.plain).accessibilityHint(LocalizedStringResource("Opens the device panel", bundle: .module))
    }
}

private struct ConfiguredWidget<Intent: Selection>: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Intent.kind.rawValue, intent: Intent.self, provider: Provider<Intent>()) { entry in Content(entry: entry) }.configurationDisplayName(Intent.title).description(
            Intent.purpose
        ).supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge, .systemExtraLargePortrait])
    }
}

private struct PanelControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Snapshot.Kind.panelControl.rawValue) { ControlWidgetButton(action: ShowPanelIntent()) { Label(ShowPanelIntent.title, systemImage: Snapshot.appSymbol) } }
            .displayName(ShowPanelIntent.title).description(.init("Open the device panel.", bundle: .module))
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
