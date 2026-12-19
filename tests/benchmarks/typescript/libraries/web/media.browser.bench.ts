import { Workload } from '@rasm/bench/workload';
import { MediaAsset } from '@rasm/web-media/asset';
import { probe } from '@rasm/web-media/ingest/probe';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INGEST = { ladder: Schema.decodeSync(Rendition.Ladder)({ widths: { _tag: 'Layout', slots: [{ minimum: 16, maximum: 16 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/png' }] }), concurrency: 1, buckets: 0 };
const THUMBHASH_COLOR_ERROR = 0.06;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/web-media', () => {
    it('image probe with its placeholder', async ({ bench, random }) => {
        const inputs = await Promise.all(
            [64, 1024].map(async (side) => {
                const draw = random.fork(`gradient ${side}`);
                const from = Array.makeBy(3, () => draw.int(0, 255));
                const to = Array.makeBy(3, () => draw.int(0, 255));
                const canvas = new OffscreenCanvas(side, side);
                const context = Option.getOrThrow(Option.fromNullishOr(canvas.getContext('2d')));
                const gradient = context.createLinearGradient(0, 0, side, side);
                gradient.addColorStop(0, `rgb(${from.join(' ')})`);
                gradient.addColorStop(1, `rgb(${to.join(' ')})`);
                context.fillStyle = gradient;
                context.fillRect(0, 0, side, side);
                return [side * side, { side, mean: Array.zipWith(from, to, (first, last) => (first + last) / 2 / 255), file: new File([await canvas.convertToBlob({ type: 'image/png' })], `gradient-${side}.png`, { type: 'image/png' }) }] as const;
            }),
        );
        await Workload.measure(bench, inputs, (workload) => [
            workload('probe pixels', {
                work: ({ file }) => Effect.runPromise(probe(file, INGEST)),
                verify: ({ asset, encoded }, { side, mean }) => {
                    assert.deepInclude(asset, { kind: 'image', width: side, height: side });
                    assert.deepStrictEqual(
                        encoded.map(({ rendition: { width, height, mime }, blob }) => [width, height, mime, blob.type]),
                        [[16, 16, 'image/png', 'image/png']],
                    );
                    const placeholder = Option.liftPredicate(asset, MediaAsset.guards.image).pipe(Option.flatMapNullishOr(Struct.get('placeholder')), Option.getOrThrow);
                    const channels = Array.fromIterable(placeholder.average().matchAll(/\d+(?:\.\d+)?/gv)).map(([channel]) => Number(channel));
                    assert.deepStrictEqual([placeholder.ratio(), channels.length], [1, mean.length]);
                    assert.isTrue(Array.zipWith(channels, mean, (channel, expected) => Math.abs(channel - expected) <= THUMBHASH_COLOR_ERROR).every(Boolean));
                },
                digest: Struct.get('asset'),
            }),
        ]);
    });
});
