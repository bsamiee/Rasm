import { assert, it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { DecodedImage } from '@rasm/web-media/ingest/decoded-image';
import { ingestFile } from '@rasm/web-media/ingest/file';
import { Ladder } from '@rasm/web-media/ladder';
import { WebMediaMetadata } from '@rasm/web-media/metadata';
import { Array, Duration, Effect, Option } from 'effect';
import { Mp3OutputFormat, WavOutputFormat, WebMOutputFormat } from 'mediabunny';
import { sampleMedia } from '#/sample-media.browser';
import { samplePicture } from '#/sample-picture.browser';

// --- [OPERATIONS] ----------------------------------------------------------------------

const colorOf = Effect.fnUntraced(function* (blob: Blob) {
    const { sample } = yield* DecodedImage.decode(blob, 'poster');
    const [red = 0, green = 0, blue = 0] = (yield* sample({ maxSize: 1, colorSpace: 'srgb' })).data;
    return { red: red > 200, green: green > 200, blue: blue > 200 };
}, Effect.scoped);

// --- [FIXTURES] ------------------------------------------------------------------------

const options = { ladder: Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 32, maximum: 64 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/jpeg' }] }) } as const;

const solid = (width: number, height: number, fill: string) => samplePicture(width, height, [[fill, 0, 0]]);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'describes a translucent photo by a placeholder of its proportions and average color',
    Effect.fnUntraced(function* () {
        const { asset } = yield* ingestFile((yield* solid(300, 150, 'rgb(51 102 204 / 0.5)')).file, options);
        const { placeholder } = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.image));
        assert(placeholder !== undefined);
        const { file } = yield* solid(1, 1, placeholder.averageColor());
        const { sample } = yield* DecodedImage.decode(file, 'average');
        const average = (yield* sample({ maxSize: 1, colorSpace: 'srgb' })).data;
        const preview = Object.assign(new Image(), { src: placeholder.dataUrl() });
        yield* Effect.promise(() => preview.decode());

        [51, 102, 204, 128].forEach((channel, index) => assert.approximately(average[index] ?? Number.NaN, channel, 12));
        assert.approximately(placeholder.aspectRatio(), 2, 0.5);
        assert.approximately(preview.naturalWidth / preview.naturalHeight, 2, 0.5);
    }),
);

it.effect.each([
    { poster: 0.5, green: true, blue: false },
    { poster: 0.9, green: false, blue: true },
])(
    'measures a video and encodes posters of its frame at $poster of its length',
    Effect.fnUntraced(function* ({ poster, green, blue }) {
        const { asset, encoded } = yield* ingestFile(yield* sampleMedia(new WebMOutputFormat()), { ...options, poster });
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));

        assert.deepInclude(video, { mime: 'video/webm', width: 64, height: 48, frameRate: 4, hasAudio: true, dynamicRange: { _tag: 'Standard' } });
        assert.match(video.type, /^video\/webm; codecs="/v);
        assert.approximately(Duration.toMillis(video.duration), 1000, 30);
        assert.deepStrictEqual(
            video.poster.map(({ width, height }) => [width, height]),
            [
                [64, 48],
                [32, 24],
            ],
        );
        assert.deepStrictEqual(yield* Effect.forEach(encoded, ({ blob }) => colorOf(blob)), [
            { red: false, green, blue },
            { red: false, green, blue },
        ]);
    }),
);

it.effect(
    'names a song by its tags and pictures it by its cover, or by the poster a caller chose',
    Effect.fnUntraced(function* () {
        const { file } = yield* solid(40, 40, 'lime');
        const data = yield* Effect.promise(() => file.bytes());
        const song = yield* sampleMedia(new Mp3OutputFormat(), { tags: { title: 'Courtyard', artist: 'Studio', album: 'Field recordings', images: [{ data, mimeType: 'image/png', kind: 'coverFront' }] } });
        const [tagged, chosen] = yield* Effect.all([ingestFile(song, options), ingestFile(song, { ...options, poster: (yield* solid(20, 20, 'blue')).file })]);

        assert.deepInclude(tagged.asset, { kind: 'audio', type: 'audio/mpeg', metadata: WebMediaMetadata.make({ title: 'Courtyard', creator: 'Studio', album: 'Field recordings' }) });
        assert.deepStrictEqual(yield* Effect.forEach([tagged, chosen], ({ encoded }) => Effect.forEach(encoded, ({ rendition: { width }, blob }) => Effect.map(colorOf(blob), (color) => ({ width, ...color })))), [
            [
                { width: 40, red: false, green: true, blue: false },
                { width: 32, red: false, green: true, blue: false },
            ],
            [{ width: 20, red: false, green: false, blue: true }],
        ]);
    }),
);

it.effect.each([new Mp3OutputFormat(), new WavOutputFormat({ metadataFormat: 'id3' })])(
    'reads a $mimeType file with one broken tag, and names it by the others',
    Effect.fnUntraced(function* (format) {
        const whole = yield* sampleMedia(format, { tags: { title: 'Courtyard', artist: 'Studio' } });
        const bytes = yield* Effect.promise(() => whole.bytes());
        const encodingAt = new TextDecoder('latin1').decode(bytes).indexOf('TIT2') + 10;
        const { asset } = yield* ingestFile(new File([bytes.with(encodingAt, 4)], whole.name, { type: whole.type }), options);

        assert.deepInclude(asset, { kind: 'audio', metadata: WebMediaMetadata.make({ creator: 'Studio' }) });
    }),
);

it.effect(
    'knows a model by its name where the browser knows no type for it',
    Effect.fnUntraced(function* () {
        const { asset, encoded } = yield* ingestFile(new File(['glTF'], 'pavilion.glb'), { ...options, poster: (yield* solid(32, 32, 'red')).file });

        assert.deepInclude(asset, { kind: 'model', mime: 'model/gltf-binary' });
        assert.deepStrictEqual(
            encoded.map(({ rendition }) => rendition.width),
            [32],
        );
    }),
);

it.effect(
    'takes a photo without a type for the format its name states, and copies it at no width it has',
    Effect.fnUntraced(function* () {
        const { canvas } = yield* samplePicture(
            64,
            64,
            Array.makeBy(32, (stripe) => [stripe % 2 === 0 ? 'lime' : 'red', 2 * stripe, 0] as const),
        );
        const jpeg = yield* Effect.promise(() => canvas.convertToBlob({ type: 'image/jpeg', quality: 1 }));
        const { asset, encoded } = yield* ingestFile(new File([jpeg], 'photo.jpg'), options);

        assert.deepInclude(asset, { kind: 'image', mime: 'image/jpeg' });
        assert.notInclude(
            encoded.map(({ rendition }) => rendition.width),
            64,
        );
    }),
);

it.effect(
    'refuses a photo whose bytes hold no image',
    Effect.fnUntraced(function* () {
        assert.deepInclude(yield* Effect.flip(ingestFile(new File(['no image'], 'photo.png', { type: 'image/png' }), options)), { reason: { _tag: 'Unreadable' }, subject: 'photo.png' });
    }),
);
