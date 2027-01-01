private import AppKit
private import Foundation
internal import HamvarIntents
internal import SwiftUI
private import WidgetKit
private import _AppIntents_SwiftUI

// --- [VIEWS] ---------------------------------------------------------------------------

struct TrackView: View {
    @Environment(\.widgetFamily) private var family
    let track: Snapshot.Track
    let artwork: Bool

    private var cover: some View {
        let size: CGFloat =
            switch family {
            case .systemSmall: 52
            case .systemMedium: 120
            case .systemLarge: 168
            default: Snapshot.Track.coverSize
            }
        return Group {
            switch track.artwork.flatMap({ NSImage(data: $0) }) {
            case let image?: Image(nsImage: image).resizable().widgetAccentedRenderingMode(.fullColor).scaledToFit()
            case nil: Image(systemName: "music.note").font(.largeTitle).frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary)
            }
        }.aspectRatio(1, contentMode: .fit).frame(maxWidth: size, maxHeight: size).clipShape(.rect(cornerRadius: 8)).accessibilityHidden(true)
    }

    private var controls: some View {
        let seekable = family != .systemSmall && track.duration != nil && track.position != nil && track.identifier != nil
        return HStack {
            if seekable {
                Button(intent: PlaybackIntent(.back, track: track)) { Label("Back \(track.skip) seconds", systemImage: "\(track.skip).arrow.trianglehead.counterclockwise") }
                Spacer()
            }
            Button(intent: PlaybackIntent(track.playing ? .pause : .play, track: track)) {
                Label(track.playing ? "Pause" : "Play", systemImage: track.playing ? "pause.fill" : "play.fill").invalidatableContent()
            }
            if seekable {
                Spacer()
                Button(intent: PlaybackIntent(.forward, track: track)) { Label("Forward \(track.skip) seconds", systemImage: "\(track.skip).arrow.trianglehead.clockwise") }
            }
        }.font(family == .systemSmall ? .body : .title2).labelStyle(.iconOnly).buttonStyle(.plain).widgetAccentable()
    }

    @ViewBuilder private var time: some View {
        if let position = track.position, let duration = track.duration {
            HStack {
                switch position {
                case .started(let start): Text(timerInterval: start...start.addingTimeInterval(duration), countsDown: false)
                case .elapsed(let elapsed): Text(Duration.seconds(elapsed), format: .time(pattern: .minuteSecond))
                }
                Spacer()
                Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond))
            }.monospacedDigit().font(.caption).foregroundStyle(.secondary).invalidatableContent()
        }
    }

    var body: some View {
        let small = family == .systemSmall
        let wide = family == .systemExtraLarge || family == .systemMedium
        let layout = wide ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 6))
        layout {
            if artwork { cover.layoutPriority(-1) }
            VStack(alignment: small ? .center : .leading, spacing: small ? 2 : 6) {
                Text(track.title).font(small ? .callout.weight(.semibold) : .headline)
                if let artist = track.artist { Text(artist).font(.subheadline).foregroundStyle(.secondary) }
                if !small { Spacer(minLength: 0) }
                if !small, family != .systemMedium { time }
                controls.frame(maxWidth: .infinity)
                if family == .systemExtraLarge || family == .systemExtraLargePortrait, let output = track.output {
                    Label(output, systemImage: "speaker.wave.2").font(.caption).foregroundStyle(.secondary)
                }
            }.lineLimit(1)
        }
    }
}
