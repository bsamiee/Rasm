private import AppKit
private import Color
private import Desktop
private import Files
internal import Foundation
private import HamvarIntents
private import Host
private import IdentifiedCollections
internal import Interface
private import NowPlaying
internal import SwiftUI
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct HUDView: View {
    let request: HUDRequest
    let settings: HUDSettings
    weak var owner: HUDController?
    private let form: HUDLayout
    private let timeout: Duration?
    private let sound: URL?
    let overlay: Overlay

    @Environment(\.motionPolicy) private var motion
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceTransparency) private var isOpaque

    init(request: HUDRequest, settings: HUDSettings, owner: HUDController) {
        (self.request, self.settings, self.owner) = (request, settings, owner)
        let screen = request.display?.screen ?? NSScreen.screens.screen(at: NSEvent.mouseLocation) ?? NSScreen.main
        let margin = Theme.panel.spacing.contentPadding
        let id = screen?.displayID?.rawValue
        let timing = Theme.panel.motion
        let interactive: Bool
        let duration: Duration? = request.press == nil ? .seconds(settings.seconds) : nil
        switch (request.content, request.event) {
        case (.low, _): (form, timeout, sound, interactive) = (settings.alert == .circular ? .circular : .compact, timing.alertDuration, settings.sound, false)
        case (.track, _): (form, timeout, sound, interactive) = (settings.largeTrack ? .expanded : .compact, .seconds(settings.trackSeconds), nil, true)
        case (.device(let device), .nearby):
            let notch = settings.notch ? screen.map { NotchGeometry.resolve(for: $0) } : nil
            switch notch {
            case let notch? where notch.hasHardwareNotch && device.freshBattery != nil:
                let frame = notch.collapsedFrame().insetBy(dx: -(notch.notchHeight + Theme.panel.spacing.lg), dy: 0)
                (form, timeout, sound, interactive) = (.notch(frame), duration, nil, false)
            case _ where settings.large && device.currentParts.contains(where: { $0.part != .single && $0.part != .combined }):
                let idle = settings.closesIfUnused ? timing.interactionTimeout : nil
                (form, timeout, sound, interactive) = (.expanded, request.preview ? duration : idle, nil, true)
            case .some, nil: (form, timeout, sound, interactive) = (.compact, duration, nil, false)
            }
        case (_, .volume), (_, .brightness), (_, .value), (_, .lock), (_, .microphone):
            (form, timeout, sound, interactive) = (.compact, request.press == nil ? timing.feedbackDuration : nil, nil, false)
        case (.label, _), (.meter, _), (.device, _): (form, timeout, sound, interactive) = (.compact, duration, nil, false)
        }
        let placement: PanelPlacement =
            form == .circular ? .screen(Theme.panel.panels.circularHUDAnchor, displayID: id) : .screen(settings.position.definition.anchor, inset: .init(width: margin, height: margin), displayID: id)
        var profile = PanelProfile.hudOverlay(level: .statusBar, interactive: interactive)
        profile.staysAboveLockScreen = !settings.hidesWhenLocked
        profile.motionPolicy = settings.reduceMotion ? .reduced : .system
        overlay = form.overlay(at: placement, profile: profile, timeout: timeout, motion: timing)
    }

    private var session: Session? { owner?.session }
    private func current(_ device: Device) -> Device { session?.devices.all[id: device.id] ?? device }

    var body: some View {
        let tier: SurfaceStyle.Tier = isOpaque || settings.reduceTransparency ? .opaque() : settings.glass ? .panel : .material()
        HUD(form, surface: tier) { entered in
            switch request.content {
            case .label:
                symbol
                Text(verbatim: request.label.title)
            case .meter(_, let fraction, _): meter(fraction)
            case .low(let device, let battery):
                let circular = form == .circular
                gauge(battery, of: device, countingDownFrom: circular ? timeout : nil, hasEntered: entered).overlay { symbol.font(circular ? .title : .caption) }
                circular ? nil : Text(verbatim: request.label.title)
                percent(battery).accessibilityHidden(true)
            case .device(let device):
                let row = current(device)
                switch form {
                case .notch:
                    symbol
                    Spacer()
                    row.freshBattery.map { gauge($0, of: row) }
                case .expanded: connection(row)
                case .compact, .circular: status(row)
                }
            case .track(let identity): session?.playback.current(matching: identity).map { PlayerView(track: $0, settings: settings, diameter: form.graphic(in: theme).diameter) }
            }
        }.foregroundStyle(.theme(.primary)).font(.body).lineLimit(1).theme { $0.surface.prefersGlass = settings.glass }.environment(session).onAppear {
            _ = sound.flatMap { NSSound(contentsOf: $0, byReference: true) }?.play()
        }
    }

    private var symbol: some View { Image(systemName: request.label.symbol).imageScale(.large).accessibilityHidden(true) }

    @ViewBuilder private func meter(_ fraction: Double) -> some View {
        Glyph(.system(request.label.symbol, variableValue: request.event == .volume ? fraction : nil)).imageScale(.large).accessibilityHidden(true)
        ProgressView(value: fraction).progressViewStyle(.meter()).frame(idealWidth: theme.progress.idealTrackWidth).accessibilityLabel(Text(verbatim: request.label.title))
        Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit().accessibilityHidden(true)
    }

    // --- [BATTERIES]

    private func tone(_ battery: Battery, of device: Device) -> SolvedColorScheme.Role { battery.tone(low: session?.store.devices.alerts(for: device.id, battery: battery).low) }

    private func percent(_ battery: Battery) -> some View { Text(verbatim: battery.percent).monospacedDigit().font(settings.largeNumbers ? .title3.bold() : .body.weight(.medium)) }

    private func gauge(_ battery: Battery, of device: Device, countingDownFrom timeout: Duration? = nil, hasEntered: Bool = true) -> some View {
        let (diameter, width) = form.graphic(in: theme)
        let tint = tone(battery, of: device)
        let countdown = motion.permitsMotion ? timeout : nil
        let value = countdown == nil || hasEntered ? battery.fraction : 1
        let isCharging = battery.isCharging == true
        return ProgressView(value: value).progressViewStyle(.circularStroke(diameter: diameter, lineWidth: width, tint: .theme(tint))).animation(
            countdown.map { .linear(duration: $0 / .seconds(1)) }, value: value
        ).overlay(alignment: .bottomTrailing) { isCharging ? Image(systemName: "bolt.fill").font(.caption).foregroundStyle(.theme(tint)).accessibilityHidden(true) : nil }.accessibilityLabel(
            Text(verbatim: battery.title(for: device))
        ).accessibilityValue(isCharging ? Text("Charging, \(battery.percent)") : Text(verbatim: battery.percent))
    }

    @ViewBuilder private func status(_ device: Device) -> some View {
        let event = request.event
        let title = request.label.title
        let battery = event == .connected || event == .nearby || event == .removed ? device.freshBattery : nil
        symbol.foregroundStyle(.theme(event == .disconnected ? .secondary : .accent))
        Text(verbatim: title).accessibilityLabel(Text(verbatim: event?.description(of: title) ?? title))
        battery.map { battery in
            Group {
                Glyph(.system(battery.symbol, variableValue: battery.fraction)).foregroundStyle(.theme(tone(battery, of: device))).accessibilityHidden(true)
                percent(battery)
            }
        }
    }

    // --- [CONNECTION]

    @ViewBuilder private func connection(_ device: Device) -> some View {
        let isReady = settings.allowsEmptyCase || device.proximity?.placement.hasEarbudInCase == true
        HStack {
            symbol
            Text(verbatim: device.name).font(.headline)
            Spacer()
            Button("Dismiss", systemImage: Theme.panel.symbols.close.name, action: dismiss).labelStyle(.iconOnly).buttonStyle(.plain).help("Dismiss")
        }
        HStack {
            ForEach(device.currentParts) { battery in
                VStack(spacing: theme.spacing.sm) {
                    gauge(battery, of: device).overlay { Image(systemName: battery.id.label?.symbol ?? request.label.symbol).accessibilityHidden(true) }
                    percent(battery).accessibilityHidden(true)
                }.frame(maxWidth: .infinity)
            }
        }
        isReady && !request.preview && device.connectionTarget == true
            ? AsyncActionButton("Connect", onFailure: { session?.report($0) }) { () async throws(HostError) in
                try await session?.devices.setConnected(true, for: device.id)
                dismiss()
            }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity, alignment: .trailing) : nil
    }

    private func dismiss() { owner?.withdraw { $0.id == request.id } }
}
