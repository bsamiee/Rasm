import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MediaAsset } from '@rasm/web-media/asset';
import { ingestFile } from '@rasm/web-media/ingest/file';
import { Rendition } from '@rasm/web-media/rendition';
import { AudioPlayer } from '@rasm/web-media/view/audio-player';
import { VideoPlayer } from '@rasm/web-media/view/video-player';
import { Duration, Effect, Option } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { Mp3OutputFormat, Mp4OutputFormat, WavOutputFormat, WebMOutputFormat } from 'mediabunny';
import { userEvent } from 'vitest/browser';
import { sampleMedia } from '#/sample-media';

// --- [FIXTURES] ------------------------------------------------------------------------

const options = { ladder: Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 32, maximum: 32 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/png' }] }), peakCount: 8 } as const;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([new WavOutputFormat(), new Mp3OutputFormat(), new Mp4OutputFormat(), new WebMOutputFormat()])(
    'plays $mimeType to its end, as long as it was measured',
    Effect.fnUntraced(function* (format) {
        const container = yield* attachElement('main');
        const file = yield* sampleMedia(format);
        const src = yield* Effect.acquireRelease(
            Effect.sync(() => URL.createObjectURL(file)),
            (url) => Effect.sync(() => URL.revokeObjectURL(url)),
        );
        const asset = yield* Effect.flatMap(ingestFile(file, options), ({ asset: described }) => Effect.fromOption(Option.liftPredicate(described, MediaAsset.isAnyOf(['audio', 'video']))));
        yield* MediaAsset.guards.audio(asset)
            ? BrowserHost.mountEffect(AudioPlayer, { audio: asset, src, label: file.name }, container, { head: false })
            : BrowserHost.mountEffect(VideoPlayer, { video: asset, source: VideoPlayer.Source.cases.Progressive.make({ src }), playback: VideoPlayer.Playback.cases.Inline.make({ label: file.name, controls: 'native' }), active: true, tracks: [] }, container, { head: false });
        const player = yield* Effect.fromNullishOr(container.querySelector<HTMLMediaElement>('audio, video'));
        player.muted = true;
        yield* Effect.promise(() => userEvent.tab());
        yield* Effect.forkScoped(Effect.promise(() => player.play()));
        yield* Effect.promise(() => expect.poll(() => [container.textContent, container.querySelector<HTMLMediaElement>('audio, video')?.ended], { timeout: 5000 }).toStrictEqual(['', true]));

        assert.approximately(player.currentTime, Duration.toSeconds(asset.duration), 0.1);
    }),
);
