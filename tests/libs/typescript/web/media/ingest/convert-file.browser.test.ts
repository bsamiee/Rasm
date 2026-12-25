import { assert, it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { Conversion } from '@rasm/web-media/ingest/conversion';
import { convertFile } from '@rasm/web-media/ingest/convert-file';
import { ingestFile } from '@rasm/web-media/ingest/file';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, Duration, Effect, Number, Option, Stream, Struct } from 'effect';
import { Conversion as MediabunnyConversion, WavOutputFormat, WebMOutputFormat } from 'mediabunny';
import { vi } from 'vitest';
import { sampleMedia } from '#/sample-media';

// --- [FIXTURES] ------------------------------------------------------------------------

const options = { ladder: Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 32, maximum: 32 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/png' }] }) } as const;

const filesOf = (conversion: Conversion, file: File) => Effect.map(Stream.runCollect(convertFile(file, conversion)), (events) => events.filter(Conversion.Event.guards.Written));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'writes a smaller, silent MP4 of the part asked for and reports its progress to the end',
    Effect.fnUntraced(function* () {
        const source = yield* sampleMedia(new WebMOutputFormat());
        const conversion = Conversion.make({ target: { _tag: 'File', mime: 'video/mp4', width: 32 }, muted: true, trim: { start: Duration.millis(500) } });
        const events = yield* Stream.runCollect(convertFile(source, conversion));
        const progress = events.filter(Conversion.Event.guards.Progressed).map(Struct.get('progress'));
        const { file, isRoot } = yield* Effect.fromOption(Array.findLast(events, Conversion.Event.guards.Written));
        const { asset } = yield* ingestFile(file, options);
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));

        assert.deepStrictEqual([file.name, file.type.split(';')[0], isRoot, video.width, video.height, video.hasAudio], ['sample.mp4', 'video/mp4', true, 32, 24, false]);
        assert.approximately(Duration.toMillis(video.duration), 500, 30);
        assert.deepStrictEqual(
            progress,
            progress.toSorted(Number.Order),
        );
        assert.strictEqual(progress.at(-1), 1);
    }),
);

it.effect(
    'writes an HLS playlist of each width whose every segment is among its files',
    Effect.fnUntraced(function* () {
        const written = yield* filesOf(Conversion.make({ target: { _tag: 'Hls', widths: [64, 32], segment: Duration.millis(500) } }), yield* sampleMedia(new WebMOutputFormat()));
        const names = written.map(({ file }) => file.name);
        const main = yield* Effect.fromOption(Array.findFirst(written, Struct.get('isRoot')));
        const playlists = yield* Effect.forEach(
            written.filter(({ file }) => file.name.endsWith('.m3u8')),
            ({ file }) => Effect.promise(() => file.text()),
        );
        const referenced = playlists.flatMap((playlist) => [...playlist.matchAll(/^[^\n#].*|(?<=URI=")[^"]+/gmv)].map(([path]) => path));

        assert.strictEqual(main.file.name, 'sample.m3u8');
        assert.deepStrictEqual([...(yield* Effect.promise(() => main.file.text())).matchAll(/RESOLUTION=(?<size>\d+x\d+)/gv)].map(({ groups }) => groups?.['size']), ['64x48', '32x24']);
        assert.sameMembers([...referenced, 'sample.m3u8'], names);
    }),
);

it.effect(
    'takes the sound of a video alone',
    Effect.fnUntraced(function* () {
        const [written] = yield* filesOf(Conversion.make({ target: { _tag: 'File', mime: 'audio/wav' } }), yield* sampleMedia(new WebMOutputFormat()));
        const { asset } = yield* ingestFile((yield* Effect.fromNullishOr(written)).file, { ...options, peakCount: 1 });
        const audio = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.audio));

        assert.deepStrictEqual([audio.type, [...audio.peaks]], ['audio/wav', [255]]);
        assert.approximately(Duration.toMillis(audio.duration), 1000, 30);
    }),
);

it.effect(
    'stops the work once its reader leaves',
    Effect.fnUntraced(function* () {
        using begun = vi.spyOn(MediabunnyConversion, 'init');
        const conversion = Conversion.make({ target: { _tag: 'File', mime: 'video/mp4', width: 32 } });
        yield* convertFile(yield* sampleMedia(new WebMOutputFormat()), conversion).pipe(Stream.take(1), Stream.runDrain);

        assert.containSubset(begun.mock.settledResults, [{ type: 'fulfilled', value: { state: 'canceled' } }]);
    }),
);

it.effect(
    'refuses a file holding nothing the target can, and bytes that hold no media',
    Effect.fnUntraced(function* () {
        const conversion = Conversion.make({ target: { _tag: 'File', mime: 'video/webm' }, muted: true });
        const refused = yield* Effect.forEach([yield* sampleMedia(new WavOutputFormat()), new File(['no media'], 'broken.mp4')], (file) => Effect.flip(Stream.runDrain(convertFile(file, conversion))));

        assert.deepStrictEqual(
            refused.map(({ subject, reason }) => [subject, reason._tag]),
            [
                ['sample.wav', 'Unsupported'],
                ['broken.mp4', 'Unreadable'],
            ],
        );
    }),
);
