private import AppKit
private import AsyncAlgorithms
private import CasePaths
private import Concurrency
private import Desktop
private import Encoding
private import Files
internal import Foundation
private import Host
internal import Hosting
private import IdentifiedCollections
private import Interface
private import Keyboard
internal import NowPlaying
internal import Observation
private import OrderedCollections
private import SwiftUI
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class HUDController {
    private(set) weak var session: Session?
    private var microphoneMuted: Bool?
    var isMuted: Bool { microphoneMuted == true }
    private var queue = HUDQueue()
    private var isVisible: Bool?
    private let overlays = OverlayController(panelTheme: .panel)
    nonisolated let keys = MediaKeySession()
    let notices = NotificationDelivery(.init(suppressDelivered: true, replacesChangedContent: true))

    var layerName: String? { queue.held.values.last { $0.event == .layer }?.label.title }

    private var request: HUDRequest? { session.flatMap { session in isVisible == true ? queue.current { $0.isEnabled(in: session) } : nil } }

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        defer {
            overlays.dismiss(animated: false)
            (queue, isVisible, self.session, microphoneMuted) = (HUDQueue(), nil, nil, nil)
        }
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in
                await self.keys.run(
                    replacing: { session.settings.indicators.replacesVolume ? [.volumeUp, .volumeDown, .mute, .brightnessUp, .brightnessDown] : [] },
                    onChange: { change in
                        switch change {
                        case .capsLock(let isEnabled): self.present(.lock(isEnabled))
                        case .volume(let fraction): self.present(.volume(fraction))
                        case .brightness(let id, let fraction): self.present(.brightness(fraction, on: id))
                        }
                    }, onFailure: session.report)
            }
            group.addTask { await self.observeDevices(in: session) }
            group.addTask { await self.observePlayback(in: session) }
            group.addTask { await self.observeInput(in: session) }
            group.addTask { await self.observeSession(in: session) }
            group.addTask { @MainActor in
                await self.notices?.responses.prefix { _ in !Task.isCancelled }.filter { $0.action == .opened }.forEach { _ in
                    session.navigation.show(.devices)
                    session.navigation.panels.detach()
                }
            }
            await Observations { self.request }.removeDuplicates { previous, next in previous?.id == next?.id }.forEach { candidate in
                switch candidate {
                case nil: overlays.dismiss(animated: isVisible == true)
                case let item?:
                    let view = HUDView(request: item, settings: session.settings.indicators, owner: self)
                    overlays.present(view.overlay, onEnd: { [weak self] _ in self?.withdraw { $0.id == item.id } }) { view }
                }
            }
            group.cancelAll()
        }
    }

    private func observeSession(in session: Session) async {
        do {
            let visibility = Observations { session.settings.indicators.hidesWhenLocked }.removeDuplicates()
            try await combineLatest(LoginSession.changes(), visibility).forEach { state, hidesWhenLocked in
                let availability = state.success?.availability
                isVisible = availability == .available || availability == .screenLocked && !hidesWhenLocked
                withdraw { _ in isVisible != true }
                do { _ = try state.get() } catch { session.report(error) }
            }
        } catch { session.report(error) }
    }

    private func observePlayback(in session: Session) async {
        await Observations { session.playback.current.flatMap { $0.isPlaying ? $0.identity : nil } }.removeDuplicates().forEach { track in
            withdraw { request in request.content[case: \.track].map { $0 != track } ?? (track != nil && request.event == .nearby && session.settings.indicators.closesOnPlayback) }
            present(track.map { HUDRequest(.track($0)) })
        }
    }

    private func observeInput(in session: Session) async {
        await Observations { session.devices.input?.isInputMuted?.success }.removeDuplicates().forEach { value in
            switch microphoneMuted {
            case nil: microphoneMuted = value
            case .some: muted(value == true)
            }
        }
    }

    // --- [REQUESTS]

    func layer(_ name: String?, for press: UUID) {
        dismiss(press)
        present(name.map { .layer($0, for: press) })
    }

    func muted(_ isMuted: Bool) {
        present(isMuted && !self.isMuted ? .microphone : nil)
        microphoneMuted = isMuted
    }

    func playing() { present(session?.playback.current.map { HUDRequest(.track($0.identity), preview: true) }) }

    func preview(_ event: HUDSettings.Event = .nearby) { Task { @MainActor [weak self] in await self?.present(self?.sample(event)) } }

    private func sample(_ event: HUDSettings.Event) async -> HUDRequest? {
        let devices = session?.devices
        let selected = devices?.lastUsed.flatMap { devices?.all[id: $0] } ?? devices?.all.first { $0.isConnected && !$0.isBuiltIn } ?? devices?.mac
        let sample: HUDRequest? =
            switch event {
            case .connected, .disconnected: selected.map { HUDRequest(.device($0)) }
            case .nearby, .removed: (devices?.all.first { $0.reading(for: .chargingCase)?.isStale == false } ?? selected).map { HUDRequest(.device($0)) }
            case .listening: devices?.all.first { $0.listeningMode != nil }.map { HUDRequest(.device($0)) }
            case .volume: keys.volume.map(HUDRequest.volume)
            case .brightness: (try? await Backlight.displayLevel(preferring: MediaKeySession.displays)).map { .brightness(Double($0.level), on: $0.id) }
            case .value: session.map { HUDRequest(.meter(String(localized: "Stays for"), Double($0.settings.indicators.seconds) / HUDSettings.duration.upperBound, "timer")) }
            case .lock: .lock(CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift))
            case .microphone: .microphone
            case .route: devices?.output.map { .route($0.name) }
            case .layer: .layer(layerName ?? String(localized: event.title))
            }
        return HUDRequest(sample?.content ?? .label(String(localized: event.title), Theme.panel.symbols.reveal.name), event: event, display: sample?.display, preview: true)
    }

    // --- [PRESENTATION]

    func present(_ request: HUDRequest?) {
        let isEnabled = session.flatMap { session in request.map { $0.isEnabled(in: session) } } == true
        queue.admit(request, isEnabled: isEnabled, isVisible: isVisible != false)
    }

    func dismiss(_ press: UUID) { queue.release(press) }
    func withdraw(where matches: (HUDRequest) -> Bool) { queue.withdraw(where: matches) }
}
