import { Workload } from '@rasm/bench/workload';
import { MediaAsset } from '@rasm/web-media/asset';
import { probe } from '@rasm/web-media/ingest/probe';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const INGEST = { ladder: Schema.decodeSync(Rendition.Ladder)({ widths: { _tag: 'Layout', slots: [{ minimum: 16, maximum: 16 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/png' }] }), concurrency: 1, buckets: 0 };
const THUMBHASH_COLOR_ERROR = 0.06;
const GRAIN_MEAN = (96 + 31.5) / 255;
const PHOTOGRAPHS = [
    { width: 1200, height: 800 },
    { width: 6000, height: 4000 },
];

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/web-media', () => {
    it('image probe with its placeholder', async ({ bench, random }) => {
        const inputs = await Promise.all(
            PHOTOGRAPHS.map(async ({ width, height }) => {
                const draw = random.fork(`photograph ${width}`);
                const canvas = new OffscreenCanvas(width, height);
                const context = Option.getOrThrow(Option.fromNullishOr(canvas.getContext('2d')));
                const grain = context.createImageData(256, 256);
                grain.data.set(draw.bytes(grain.data.length).map((sample, index) => (index % 4 === 3 ? 255 : 96 + (sample >> 2))));
                const tile = new OffscreenCanvas(grain.width, grain.height);
                tile.getContext('2d')?.putImageData(grain, 0, 0);
                context.fillStyle = Option.getOrThrow(Option.fromNullishOr(context.createPattern(tile, 'repeat')));
                context.fillRect(0, 0, width, height);
                return [width * height, { width, height, file: new File([await canvas.convertToBlob({ type: 'image/jpeg', quality: 0.9 })], `photograph-${width}.jpg`, { type: 'image/jpeg' }) }] as const;
            }),
        );
        await Workload.measure(bench, inputs, (workload) => [
            workload('probe pixels', {
                work: ({ file }) => Effect.runPromise(probe(file, INGEST)),
                verify: ({ asset, encoded }, { width, height }) => {
                    assert.deepInclude(asset, { kind: 'image', width, height });
                    assert.deepStrictEqual(
                        encoded.map(({ rendition: { width: rendered, mime }, blob }) => [rendered, mime, blob.type]),
                        [[16, 'image/png', 'image/png']],
                    );
                    const placeholder = Option.liftPredicate(asset, MediaAsset.guards.image).pipe(Option.flatMapNullishOr(Struct.get('placeholder')), Option.getOrThrow);
                    const [red, green, blue, alpha] = Array.fromIterable(placeholder.average().matchAll(/\d+(?:\.\d+)?/gv)).map(([channel]) => Number(channel));
                    [red, green, blue].forEach((channel) => assert.closeTo(channel ?? 0, GRAIN_MEAN, THUMBHASH_COLOR_ERROR));
                    assert.strictEqual(alpha, 1);
                },
                digest: Struct.get('asset'),
            }),
        ]);
    });
});
