private import AppKit
private import Applications
private import Color
private import Desktop
internal import Foundation
private import HamvarIntents
private import Host
private import IdentifiedCollections
internal import Interface
private import NowPlaying
internal import SwiftUI
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct IndicatorView: View {
    enum Form: Equatable {
        case small
        case large
        case notch(CGRect)
        case ring

        var entrance: TimeInterval {
            switch self {
            case .small: 0.25
            case .large: 0.45
            case .notch: 0.30
            case .ring: 0.50
            }
        }
    }

    let indicator: Indicator
    let settings: IndicatorSettings
    weak var owner: Indicators?
    let form: Form
    let placement: PanelPlacement

    init(indicator: Indicator, settings: IndicatorSettings, owner: Indicators) {
        self.indicator = indicator
        self.settings = settings
        self.owner = owner
        let screen = indicator.display?.screen ?? NSScreen.screens.screen(at: NSEvent.mouseLocation) ?? NSScreen.main
        switch indicator.content {
        case .low: form = settings.alert == .ring ? .ring : .small
        case .track: form = settings.largeTrack ? .large : .small
        case .device(let device) where indicator.event == .nearby:
            let notch = settings.notch ? screen.map { NotchGeometry.resolve(for: $0) } : nil
            switch notch {
            case let notch? where notch.hasHardwareNotch && device.freshBattery != nil:
                let wing = notch.notchHeight + Theme.panel.spacing.lg
                form = .notch(notch.collapsedFrame().insetBy(dx: -wing, dy: 0))
            default: form = settings.large && device.currentParts.contains { $0.part != .single && $0.part != .combined } ? .large : .small
            }
        default: form = .small
        }
        let point: UnitPoint =
            switch settings.position {
            case .left: .topLeading
            case .center: .top
            case .right: .topTrailing
            }
        let margin = Theme.panel.spacing.contentPadding
        let id = screen?.displayID?.rawValue
        placement =
            switch form {
            case .notch(let frame): .frame(frame)
            case .ring: .screen(.init(x: 0.5, y: 1.0 / 3), displayID: id)
            case .small, .large: .screen(point, inset: .init(width: margin, height: margin), displayID: id)
            }
    }

    var profile: PanelProfile {
        let interactive =
            switch indicator.content {
            case .track: true
            default: form == .large
            }
        var profile = PanelProfile.hudOverlay(level: .statusBar, interactive: interactive)
        profile.staysAboveLockScreen = !settings.hidesWhenLocked
        profile.motionPolicy = settings.reduceMotion ? .reduced : .system
        profile.transition = .init(openDuration: form.entrance, closeDuration: form == .ring ? form.entrance : Theme.panel.motion.panelCloseDuration, closedScale: 1, anchor: .top)
        return profile
    }

    var hold: Duration? {
        switch (indicator.content, indicator.event) {
        case (.low, _): .seconds(form == .ring ? 4 : 6)
        case (.track, _): .seconds(settings.trackSeconds)
        case (_, _) where indicator.press != nil: nil
        case (.device, .nearby) where form == .large && !indicator.preview: settings.closesIfUnused ? .seconds(10) : nil
        case (_, .volume), (_, .brightness), (_, .value), (_, .lock), (_, .microphone): .seconds(2)
        default: .seconds(settings.seconds)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IndicatorView {
    var body: some View {
        Card(display: self).id(indicator.id).theme { $0.surface.prefersGlass = settings.glass }.environment(\.colorScheme, .dark).task(id: indicator.id) {
            switch hold {
            case let duration?:
                do {
                    try await Task.sleep(for: duration + .seconds(form.entrance))
                    owner?.finish(indicator.id)
                } catch {}
            case nil: break
            }
        }
    }

    private struct Card: View {
        let display: IndicatorView
        @Environment(\.motionPolicy) private var motion
        @Environment(\.theme) private var theme
        @Environment(\.accessibilityReduceTransparency) private var opaque
        @State private var visible = false

        private var indicator: Indicator { display.indicator }
        private var session: Session? { display.owner?.session }
        private var device: Device? {
            switch indicator.content {
            case .device(let item), .low(let item, _): session?.devices.all[id: item.id] ?? item
            default: nil
            }
        }
        private var settings: IndicatorSettings { display.settings }
        private var expanded: Bool { display.form == .large }
        private var inNotch: Bool {
            switch display.form {
            case .notch: true
            default: false
            }
        }

        var body: some View {
            let duration = display.form.entrance
            let overlay = inNotch ? Animation.spring(duration: duration) : .easeOut(duration: duration)
            let reduced = !motion.permitsMotion
            let entered = visible || reduced
            content.foregroundStyle(.theme(.primary)).font(.body).lineLimit(1).blur(radius: entered ? 0 : theme.spacing.sm).scaleEffect(
                entered || !inNotch ? 1 : theme.motion.scaleFadeFactor, anchor: .top
            ).offset(y: entered || display.form != .small ? 0 : theme.motion.slideFadeOffset).onAppear { withAnimation(reduced ? nil : overlay) { visible = true } }
        }

        @ViewBuilder private var content: some View {
            let tier: SurfaceStyle.Tier = opaque || settings.reduceTransparency ? .opaque() : settings.glass ? .panel : .material()
            switch display.form {
            case .notch(let frame):
                HStack {
                    symbol
                    Spacer()
                    device?.freshBattery.map { gauge($0, diameter: 22, width: 2.5) }
                }.padding(.horizontal, theme.spacing.lg).frame(width: frame.width, height: frame.height).background(
                    .black, in: .rect(bottomLeadingRadius: theme.radii.panel, bottomTrailingRadius: theme.radii.panel))
            case .ring:
                switch indicator.content {
                case .low(_, let battery):
                    VStack(spacing: theme.spacing.sm) {
                        gauge(battery, diameter: 104, width: 6).overlay { symbol.font(.title) }
                        percent(battery).accessibilityHidden(true)
                    }.frame(width: 150, height: 150).surface(tier, in: Circle())
                default: EmptyView()
                }
            case .large:
                VStack(spacing: theme.spacing.lg) {
                    switch indicator.content {
                    case .device: device.map { connection($0) }
                    case .track: playback
                    default: compact
                    }
                }.padding(theme.spacing.lg).frame(width: 340).surface(tier, in: theme.surfaceShape(.panel))
            case .small:
                HStack(spacing: theme.spacing.md) { compact }.padding(.horizontal, theme.spacing.lg).padding(.vertical, theme.spacing.sm).fixedSize(horizontal: false, vertical: true).frame(
                    maxWidth: 340, minHeight: 44
                ).surface(tier, in: Capsule())
            }
        }

        @ViewBuilder private var compact: some View {
            switch indicator.content {
            case .label:
                symbol
                Text(verbatim: indicator.title)
            case .meter(let title, let fraction, _):
                Glyph(.system(indicator.symbol, variableValue: indicator.event == .volume ? fraction : nil)).imageScale(.large).accessibilityHidden(true)
                ProgressView(value: fraction).progressViewStyle(.meter()).frame(width: 130).accessibilityLabel(Text(verbatim: title))
                Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit().accessibilityHidden(true)
            case .device:
                symbol.foregroundStyle(indicator.event == .disconnected ? .theme(.secondary) : .theme(.accent))
                Text(verbatim: indicator.title).accessibilityLabel(Text(verbatim: eventDescription))
                switch indicator.event {
                case .connected, .nearby, .removed:
                    if let battery = device?.freshBattery {
                        Glyph(.system(battery.charging == true ? "battery.100percent.bolt" : "battery.100percent", variableValue: battery.level / 100)).foregroundStyle(.theme(tone(battery)))
                            .accessibilityHidden(true)
                        percent(battery)
                    }
                default: EmptyView()
                }
            case .low(_, let battery):
                gauge(battery, diameter: 32, width: 3).overlay { symbol.font(.caption) }
                Text(verbatim: indicator.title)
                percent(battery).accessibilityHidden(true)
            case .track: playback
            }
        }

        private var symbol: some View { Image(systemName: indicator.symbol).imageScale(.large).accessibilityHidden(true) }

        private var eventDescription: String {
            switch indicator.event {
            case .connected: String(localized: "\(indicator.title) connected")
            case .disconnected: String(localized: "\(indicator.title) disconnected")
            case .removed: String(localized: "\(indicator.title) removed from case")
            case .nearby: String(localized: "\(indicator.title) case opened")
            default: indicator.title
            }
        }

        private func tone(_ battery: Battery) -> SolvedColorScheme.Role { battery.tone(low: device.flatMap { session?.store.preferences.devices.alerts(for: $0.id, battery: battery).low }) }

        private func percent(_ battery: Battery) -> some View { Text(verbatim: battery.percent).monospacedDigit().font(settings.largeNumbers ? .title3.bold() : .body.weight(.medium)) }

        private func gauge(_ battery: Battery, diameter: CGFloat, width: CGFloat) -> some View {
            let level = battery.level / 100
            let counting = display.form == .ring && motion.permitsMotion
            let value = counting && !visible ? 1 : level
            let title = device.map { battery.title(for: $0) } ?? indicator.title
            return ProgressView(value: value).progressViewStyle(.ring(diameter: diameter, lineWidth: width, tint: .theme(tone(battery)))).animation(
                counting ? .linear(duration: (display.hold ?? .zero) / .seconds(1)) : nil, value: value
            ).overlay(alignment: .bottomTrailing) { if battery.charging == true { Image(systemName: "bolt.fill").font(.caption).foregroundStyle(.theme(tone(battery))).accessibilityHidden(true) } }
                .accessibilityLabel(Text(verbatim: title)).accessibilityValue(battery.charging == true ? Text("Charging, \(battery.percent)") : Text(verbatim: battery.percent))
        }

        // --- [CONNECTION]

        @ViewBuilder private func connection(_ device: Device) -> some View {
            let parts = device.currentParts
            HStack {
                symbol
                Text(verbatim: device.name).font(.headline)
                Spacer()
                Button("Dismiss", systemImage: "xmark") { display.owner?.finish(indicator.id) }.labelStyle(.iconOnly).buttonStyle(.plain).help("Dismiss")
            }
            HStack {
                ForEach(parts) { battery in
                    VStack(spacing: theme.spacing.sm) {
                        gauge(battery, diameter: 54, width: 4).overlay {
                            switch battery.part.snapshot.label {
                            case let part?: Image(systemName: part.symbol).accessibilityHidden(true)
                            case nil: symbol
                            }
                        }
                        percent(battery).accessibilityHidden(true)
                    }.frame(maxWidth: .infinity)
                }
            }
            if let session, !indicator.preview, device.canToggleConnection, !device.isConnected, settings.allowsEmptyCase || device.proximity?.placement.hasPodInCase == true {
                AsyncActionButton("Connect", onFailure: { session.report($0) }) { () async throws(HostError) in
                    try await session.devices.setConnected(true, for: device.id)
                    display.owner?.finish(indicator.id)
                }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }

        // --- [PLAYBACK]

        @ViewBuilder private var playback: some View { if case .track(let identity) = indicator.content, let track = session?.playback.current, track.identity == identity { player(track) } }

        @ViewBuilder private func player(_ track: Playback) -> some View {
            let size: CGFloat = expanded ? 56 : 30
            let artwork = track.artwork.flatMap { NSImage(data: $0) }
            HStack(spacing: theme.spacing.md) {
                Group {
                    switch artwork {
                    case let image?: Image(nsImage: image).resizable().scaledToFill().accessibilityHidden(true)
                    case nil: symbol
                    }
                }.frame(width: size, height: size).clipShape(.rect(cornerRadius: theme.radii.control)).shadow(
                    radius: settings.artworkDepth ? theme.spacing.sm : 0, y: settings.artworkDepth ? theme.spacing.xs : 0)
                VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                    Text(verbatim: track.title).font(expanded ? .headline : .body)
                    track.artist.map { Text(verbatim: $0).font(.caption).foregroundStyle(.secondary) }
                }
                if expanded { Spacer() } else { transport(track) }
            }
            if expanded {
                if track.position != nil || track.duration != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        HStack {
                            track.elapsed(at: tick.date).map { elapsed in Text(Duration.seconds(elapsed), format: .time(pattern: .minuteSecond)) }
                            Spacer()
                            track.duration.map { duration in Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond)) }
                        }.monospacedDigit().font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: theme.spacing.xl) {
                    if track.position != nil { skip(-settings.skip) }
                    transport(track)
                    if track.position != nil { skip(settings.skip) }
                }
            }
        }

        private func transport(_ track: Playback) -> some View {
            control(track.isPlaying ? .pause : .resume, title: track.isPlaying ? "Pause" : "Resume", symbol: track.isPlaying ? "pause.fill" : "play.fill")
        }

        private func skip(_ seconds: Int) -> some View {
            let title: LocalizedStringResource = seconds < 0 ? "Back \(settings.skip) seconds" : "Forward \(settings.skip) seconds"
            let symbol = seconds < 0 ? "\(settings.skip).arrow.trianglehead.counterclockwise" : "\(settings.skip).arrow.trianglehead.clockwise"
            return control(.skip(by: .seconds(seconds)), title: title, symbol: symbol)
        }

        private func control(_ action: Playback.Action, title: LocalizedStringResource, symbol: String) -> some View {
            AsyncActionButton(
                cancelsOnDisappear: true, onFailure: { session?.report($0) },
                action: { () async throws(ApplicationError) in
                    switch (indicator.content, session?.playback) {
                    case (.track(let identity), let player?) where player.current?.identity == identity:
                        try await player.control(action, application: identity.application, trackIdentifier: identity.identifier)
                    default: break
                    }
                }
            ) { Label(title, systemImage: symbol) }.labelStyle(.iconOnly).buttonStyle(.plain).help(Text(title))
        }
    }
}
