private import AppKit
private import Foundation
internal import HamvarIntents
internal import SwiftUI
private import WidgetKit
private import _AppIntents_SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct TrackView: View {
    @Environment(\.widgetFamily) private var family
    let track: Snapshot.Track
    let showsArtwork: Bool

    private var cover: some View {
        Group {
            switch track.artwork.flatMap({ NSImage(data: $0) }) {
            case let image?: Image(nsImage: image).resizable().widgetAccentedRenderingMode(.fullColor).scaledToFit()
            case nil: Image(systemName: "music.note").font(.largeTitle).frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary)
            }
        }.aspectRatio(1, contentMode: .fit).clipShape(.containerRelative).accessibilityHidden(true)
    }

    private func controls(_ layout: WidgetFamily.Presentation, seekable: Bool) -> some View {
        let toggle: (title: LocalizedStringResource, symbol: String) = track.isPlaying ? (.init("Pause", bundle: .module), "pause.fill") : (.init("Play", bundle: .module), "play.fill")
        let play = Button(intent: PlaybackIntent(track)) { Label(toggle.title, systemImage: toggle.symbol).invalidatableContent() }
        return HStack {
            if seekable {
                Button(intent: SkipPlaybackIntent(track, forward: false)) {
                    Label(LocalizedStringResource("Back \(track.skip.rawValue) seconds", bundle: .module), systemImage: track.skip.symbols.back)
                }
                Spacer()
                play
                Spacer()
                Button(intent: SkipPlaybackIntent(track, forward: true)) {
                    Label(LocalizedStringResource("Forward \(track.skip.rawValue) seconds", bundle: .module), systemImage: track.skip.symbols.forward)
                }
            } else {
                play
            }
        }.font(layout.controlFont).labelStyle(.iconOnly).buttonStyle(.plain).widgetAccentable()
    }

    private func time(_ position: Snapshot.Track.Position, duration: TimeInterval) -> some View {
        HStack {
            switch position {
            case .started(let start): Text(timerInterval: start...start.addingTimeInterval(duration), countsDown: false)
            case .elapsed(let elapsed): Text(Duration.seconds(elapsed), format: .time(pattern: .minuteSecond))
            }
            Spacer()
            Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond))
        }.monospacedDigit().font(.caption).foregroundStyle(.secondary).invalidatableContent()
    }

    var body: some View {
        let layout = family.presentation
        let progress = track.position.flatMap { position in track.duration.map { (position, $0) } }
        layout.stack {
            showsArtwork ? cover.layoutPriority(-1) : nil
            VStack(alignment: layout.alignment) {
                Text(track.title).font(layout.titleFont)
                track.artist.map { Text($0).font(.subheadline).foregroundStyle(.secondary) }
                layout.showsSpacer ? Spacer(minLength: 0) : nil
                layout.showsTime ? progress.map { time($0.0, duration: $0.1) } : nil
                controls(layout, seekable: !layout.compact && progress != nil && track.identifier != nil).frame(maxWidth: .infinity)
                track.output.map { output in
                    layout.named
                        ? Label {
                            Text(output)
                        } icon: {
                            track.outputSymbol.map { Image(systemName: $0) }
                        }.font(.caption).foregroundStyle(.secondary) : nil
                }
            }.lineLimit(1)
        }
    }
}
