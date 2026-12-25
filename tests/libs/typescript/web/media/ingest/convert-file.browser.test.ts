import { assert, it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { convertFile } from '@rasm/web-media/ingest/convert-file';
import { ingestFile } from '@rasm/web-media/ingest/file';
import { MediaConversion } from '@rasm/web-media/ingest/media-conversion';
import { Ladder } from '@rasm/web-media/ladder';
import { Array, Duration, Effect, Number, Option, Stream, Struct } from 'effect';
import { Conversion, MovOutputFormat, Mp4OutputFormat, WavOutputFormat, WebMOutputFormat } from 'mediabunny';
import { vi } from 'vitest';
import { sampleMedia } from '#/sample-media.browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const options = { ladder: Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 32, maximum: 32 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/png' }] }) } as const;

const filesOf = (conversion: MediaConversion, file: File) => Effect.map(Stream.runCollect(convertFile(file, conversion)), (events) => events.filter(MediaConversion.Event.guards.Written));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'writes a smaller, silent MP4 of the part asked for and reports its progress to the end',
    Effect.fnUntraced(function* () {
        const source = yield* sampleMedia(new WebMOutputFormat());
        const conversion = MediaConversion.make({ target: { _tag: 'File', mime: 'video/mp4', width: 32 }, muted: true, trim: { start: Duration.millis(500) } });
        const events = yield* Stream.runCollect(convertFile(source, conversion));
        const progress = events.filter(MediaConversion.Event.guards.Progressed).map(Struct.get('progress'));
        const { file, isRoot } = yield* Effect.fromOption(Array.findLast(events, MediaConversion.Event.guards.Written));
        const { asset } = yield* ingestFile(file, options);
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));

        assert.deepStrictEqual([file.name, file.type, isRoot, video.width, video.height, video.hasAudio], ['sample.mp4', 'video/mp4', true, 32, 24, false]);
        assert.approximately(Duration.toMillis(video.duration), 500, 30);
        assert.deepStrictEqual(progress, progress.toSorted(Number.Order));
        assert.strictEqual(progress.at(-1), 1);
    }),
);

it.effect(
    'writes an HLS playlist of each width whose every segment is among its files',
    Effect.fnUntraced(function* () {
        const written = yield* filesOf(MediaConversion.make({ target: { _tag: 'Hls', widths: [64, 32], segmentDuration: Duration.millis(500) } }), yield* sampleMedia(new WebMOutputFormat()));
        const names = written.map(({ file }) => file.name);
        const main = yield* Effect.fromOption(Array.findFirst(written, Struct.get('isRoot')));
        const playlists = yield* Effect.forEach(
            written.filter(({ file }) => file.name.endsWith('.m3u8')),
            ({ file }) => Effect.promise(() => file.text()),
        );
        const referenced = playlists.flatMap((playlist) => [...playlist.matchAll(/^[^\n#].*|(?<=URI=")[^"]+/gmv)].map(([path]) => path));

        assert.strictEqual(main.file.name, 'sample.m3u8');
        assert.deepStrictEqual(
            [...(yield* Effect.promise(() => main.file.text())).matchAll(/RESOLUTION=(?<size>\d+x\d+)/gv)].map(({ groups }) => groups?.['size']),
            ['64x48', '32x24'],
        );
        assert.sameMembers([...referenced, 'sample.m3u8'], names);
    }),
);

it.effect.each([
    { format: new MovOutputFormat(), own: 'video/quicktime', other: 'video/mp4' },
    { format: new Mp4OutputFormat(), own: 'video/mp4', other: 'video/quicktime' },
] as const)(
    'leaves the place in a $own file behind in any format, and keeps it for a caller who asks',
    Effect.fnUntraced(function* ({ format, own, other }) {
        const place = '+35.6892+051.3890/';
        const recorded = yield* sampleMedia(format, { tags: { raw: { '©xyz': place } } });
        const conversions = [MediaConversion.make({ target: { _tag: 'File', mime: own } }), MediaConversion.make({ target: { _tag: 'File', mime: other } }), MediaConversion.make({ target: { _tag: 'File', mime: own }, metadata: 'keep' })];
        const written = yield* Effect.forEach(conversions, (conversion) => filesOf(conversion, recorded));
        const texts = yield* Effect.forEach([recorded, ...written.flat().map(Struct.get('file'))], (file) => Effect.promise(() => file.text()));

        assert.deepStrictEqual(
            texts.map((text) => text.includes(place)),
            [true, false, false, true],
        );
    }),
);

it.effect.each([
    { mime: 'audio/aac', type: 'audio/aac' },
    { mime: 'audio/flac', type: 'audio/flac' },
    { mime: 'audio/mpeg', type: 'audio/mpeg' },
    { mime: 'audio/ogg', type: 'audio/ogg; codecs="opus"' },
    { mime: 'audio/wav', type: 'audio/wav' },
] as const)(
    'takes the sound of a video as $mime, as long as it was',
    Effect.fnUntraced(function* ({ mime, type }) {
        const [written] = yield* filesOf(MediaConversion.make({ target: { _tag: 'File', mime } }), yield* sampleMedia(new WebMOutputFormat()));
        const { asset } = yield* ingestFile((yield* Effect.fromNullishOr(written)).file, { ...options, peakCount: 1 });
        const audio = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.audio));

        assert.deepInclude(audio, { mime, type });
        assert.approximately(Duration.toMillis(audio.duration), 1000, 60);
    }),
);

it.effect(
    'stops the work once its reader leaves',
    Effect.fnUntraced(function* () {
        using begun = vi.spyOn(Conversion, 'init');
        const conversion = MediaConversion.make({ target: { _tag: 'File', mime: 'video/mp4', width: 32 } });
        yield* convertFile(yield* sampleMedia(new WebMOutputFormat()), conversion).pipe(Stream.take(1), Stream.runDrain);

        assert.containSubset(begun.mock.settledResults, [{ type: 'fulfilled', value: { state: 'canceled' } }]);
    }),
);

it.effect(
    'refuses a file holding nothing the target can, and bytes that hold no media',
    Effect.fnUntraced(function* () {
        const conversion = MediaConversion.make({ target: { _tag: 'File', mime: 'video/webm' }, muted: true });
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
