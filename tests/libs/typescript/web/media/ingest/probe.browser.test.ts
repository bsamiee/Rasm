import { assert, it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { probe } from '@rasm/web-media/ingest/probe';
import { Rendition } from '@rasm/web-media/rendition';
import { Duration, Effect, Option } from 'effect';
import { BufferTarget, CanvasSource, Output, Quality, WebMOutputFormat } from 'mediabunny';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IMAGE_HEADER_END = 33;
const options = { ladder: Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 32, maximum: 64 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/jpeg' }] }), concurrency: 1, buckets: 1 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const solid = Effect.fnUntraced(function* (width: number, height: number, fill: string) {
    const context = yield* Effect.fromNullishOr(new OffscreenCanvas(width, height).getContext('2d'));
    paint(context, fill);
    return context;
});

const paint = (context: OffscreenCanvasRenderingContext2D, fill: string) => {
    Object.assign(context, { fillStyle: fill });
    context.fillRect(0, 0, context.canvas.width, context.canvas.height);
};

const probeImage = Effect.fnUntraced(function* (parts: BlobPart[]) {
    const { asset, encoded } = yield* probe(new File(parts, 'photo.png', { type: 'image/png' }), options);
    return { asset: yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.image)), encoded };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'describes a translucent photo by a placeholder of its proportions and average color',
    Effect.fnUntraced(function* () {
        const { canvas } = yield* solid(300, 150, 'rgb(51 102 204 / 0.5)');
        const { asset } = yield* probeImage([yield* Effect.promise(() => canvas.convertToBlob())]);
        const placeholder = yield* Effect.fromNullishOr(asset.placeholder);
        const average = (yield* solid(1, 1, placeholder.average())).getImageData(0, 0, 1, 1).data;
        const preview = Object.assign(new Image(), { src: placeholder.dataUrl() });
        yield* Effect.promise(() => preview.decode());

        [51, 102, 204, 128].forEach((sample, index) => assert.approximately(average[index] ?? Number.NaN, sample, 12));
        assert.approximately(placeholder.ratio(), 2, 0.5);
        assert.approximately(preview.naturalWidth / preview.naturalHeight, 2, 0.5);
    }),
);

it.effect(
    'drops each rendition larger than the file it replaces',
    Effect.fnUntraced(function* () {
        const { canvas } = yield* solid(8, 4, 'red');
        const { asset, encoded } = yield* probeImage([yield* Effect.promise(() => canvas.convertToBlob())]);

        assert.deepStrictEqual([asset.width, asset.height, asset.renditions, encoded], [8, 4, [], []]);
    }),
);

it.effect.each([
    { profile: 'no color chunk', chunk: [], dynamicRange: { _tag: 'Standard' } },
    { profile: 'a BT.2100 PQ color chunk', chunk: [0, 0, 0, 4, ...new TextEncoder().encode('cICP'), 9, 16, 0, 1, 77, 35, 35, 254], dynamicRange: { _tag: 'High', transfer: 'pq' } },
] as const)(
    'reads $dynamicRange._tag dynamic range from a PNG with $profile',
    Effect.fnUntraced(function* ({ chunk, dynamicRange }) {
        const { canvas } = yield* solid(8, 4, 'red');
        const png = yield* Effect.promise(() => canvas.convertToBlob());
        const { asset } = yield* probeImage([png.slice(0, IMAGE_HEADER_END), Uint8Array.from(chunk), png.slice(IMAGE_HEADER_END)]);

        assert.deepStrictEqual(asset.dynamicRange, dynamicRange);
    }),
);

it.effect(
    'measures a video and encodes posters of its middle frame',
    Effect.fnUntraced(function* () {
        const source = yield* solid(64, 48, 'red');
        const target = new BufferTarget();
        const output = new Output({ format: new WebMOutputFormat(), target });
        const frames = new CanvasSource(source.canvas, { codec: 'vp8', quality: new Quality('high') });
        output.addVideoTrack(frames);
        yield* Effect.promise(() => output.start());
        yield* Effect.forEach(
            [
                { color: 'red', start: 0, duration: 0.25 },
                { color: 'lime', start: 0.25, duration: 0.5 },
                { color: 'blue', start: 0.75, duration: 0.25 },
            ],
            ({ color, start, duration }) =>
                Effect.promise(() => {
                    paint(source, color);
                    return frames.add(start, duration);
                }),
            { discard: true },
        );
        yield* Effect.promise(() => output.finalize());
        const { asset, encoded } = yield* probe(new File([yield* Effect.fromNullishOr(target.buffer)], 'walkthrough.webm', { type: 'video/webm' }), options);
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));
        const poster = yield* Effect.fromNullishOr(encoded[0]);
        const bitmap = yield* Effect.promise(() => createImageBitmap(poster.blob));
        const surface = yield* solid(bitmap.width, bitmap.height, 'black');
        surface.drawImage(bitmap, 0, 0);
        const [red = 0, green = 255, blue = 255] = surface.getImageData(32, 24, 1, 1).data;

        assert.deepStrictEqual([video.width, video.height, Duration.toMillis(video.duration), video.codecs, video.dynamicRange], [64, 48, 1000, ['vp8'], { _tag: 'Standard' }]);
        assert.deepStrictEqual(
            video.poster.map(({ width, height }) => [width, height]),
            [
                [64, 48],
                [32, 24],
            ],
        );
        assert.isBelow(red, 25);
        assert.isAbove(green, 230);
        assert.isBelow(blue, 25);
    }),
);

it.effect(
    'refuses a photo whose bytes hold no image',
    Effect.fnUntraced(function* () {
        assert.deepInclude(yield* Effect.flip(probeImage(['no image'])), { reason: { _tag: 'Unreadable' }, subject: 'photo.png' });
    }),
);
