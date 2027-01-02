private import AppKit
private import Applications
internal import Foundation
internal import HamvarIntents
internal import Interface
internal import NowPlaying
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct PlayerView: View {
    let track: Playback
    let settings: HUDSettings
    let diameter: CGFloat
    private var isExpanded: Bool { settings.largeTrack }

    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme

    var body: some View {
        let skip = settings.interval
        HStack(spacing: theme.spacing.md) {
            cover
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                Text(verbatim: track.title).font(isExpanded ? .headline : .body)
                track.artist.map { Text(verbatim: $0).font(.caption).foregroundStyle(.secondary) }
            }
            switch isExpanded {
            case true: Spacer()
            case false: transport
            }
        }
        isExpanded && (track.position != nil || track.duration != nil) ? time : nil
        isExpanded
            ? HStack(spacing: theme.spacing.xl) {
                track.position.map { _ in control(.skip(by: .seconds(-skip.rawValue)), title: "Back \(skip.rawValue) seconds", symbol: skip.symbols.back) }
                transport
                track.position.map { _ in control(.skip(by: .seconds(skip.rawValue)), title: "Forward \(skip.rawValue) seconds", symbol: skip.symbols.forward) }
            } : nil
    }

    private var cover: some View {
        let depth = settings.artworkDepth ? theme.spacing : nil
        let image = track.artwork.flatMap { NSImage(data: $0) }
        return Group {
            switch image {
            case let cover?: Image(nsImage: cover).resizable().scaledToFill().accessibilityHidden(true)
            case nil: Image(systemName: "music.note").scaledToFit().accessibilityHidden(true)
            }
        }.frame(width: diameter, height: diameter).clipShape(.rect(cornerRadius: theme.radii.control)).shadow(radius: depth?.sm ?? 0, y: depth?.xs ?? 0)
    }

    private var time: some View {
        HStack {
            track.position.map { position in
                TimelineView(.animation(minimumInterval: 1 / max(1, abs(position.rate)), paused: !track.isPlaying || position.rate == 0)) { tick in
                    Text(Duration.seconds(track.elapsed(at: tick.date) ?? position.seconds), format: .time(pattern: .minuteSecond))
                }
            }
            Spacer()
            track.duration.map { Text(Duration.seconds($0), format: .time(pattern: .minuteSecond)) }
        }.monospacedDigit().font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var transport: some View {
        let (action, title, symbol): (Playback.Action, LocalizedStringResource, String) = track.isPlaying ? (.pause, "Pause", theme.symbols.pause.name) : (.resume, "Resume", theme.symbols.play.name)
        control(action, title: title, symbol: symbol)
    }

    private func control(_ action: Playback.Action, title: LocalizedStringResource, symbol: String) -> some View {
        AsyncActionButton(
            cancelsOnDisappear: true, onFailure: { session.report($0) }, action: { () async throws(ApplicationError) in try await session.playback.control(action, matching: track.identity) }
        ) { Label(title, systemImage: symbol) }.labelStyle(.iconOnly).buttonStyle(.plain).help(Text(title))
    }
}
