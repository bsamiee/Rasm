import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { MediaAsset } from '@rasm/web-media/asset';
import { probe } from '@rasm/web-media/ingest/probe';
import { Rendition } from '@rasm/web-media/rendition';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(64, 1024);

const INGEST = {
    ladder: Schema.decodeUnknownSync(Rendition.Ladder)({ widths: { _tag: 'Layout', slots: [{ minimum: 16, maximum: 16 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/png' }] }),
    concurrency: 1,
    buckets: 0,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/web-media', () => {
    it('probe placeholder pixel reduction and thumbhash encode', async ({ bench, random }) => {
        const files = await Promise.all(
            Array.map(SIZES, async (size) => {
                const source = random.fork(`plate-${size}`);
                const color = () => `oklch(${source.float(0.3, 0.9)} ${source.float(0.02, 0.2)} ${source.int(0, 360)})`;
                const canvas = new OffscreenCanvas(size, size);
                const context = Option.getOrThrow(Option.fromNullishOr(canvas.getContext('2d')));
                const gradient = context.createLinearGradient(0, 0, size, size);
                gradient.addColorStop(0, color());
                gradient.addColorStop(1, color());
                context.fillStyle = gradient;
                context.fillRect(0, 0, size, size);
                Array.makeBy(48, () => ({ fill: color(), x: source.int(0, size), y: source.int(0, size), extent: source.int(1, size / 4) })).forEach(({ fill, x, y, extent }) => {
                    context.fillStyle = fill;
                    context.fillRect(x, y, extent, extent);
                });
                return { size, file: new File([await canvas.convertToBlob({ type: 'image/png' })], `plate-${size}.png`, { type: 'image/png' }) };
            }),
        );
        const rows = Array.map(files, ({ size, file }) => [
            BenchmarkCase.async(bench, `probe ${size * size} pixels`, {
                work: () => Effect.runPromise(probe(file, INGEST)),
                validate: ({ asset, encoded }) => {
                    assert.deepInclude(asset, { kind: 'image', width: size, height: size });
                    assert.closeTo(
                        Option.liftPredicate(asset, MediaAsset.guards.image).pipe(
                            Option.flatMapNullishOr(Struct.get('placeholder')),
                            Option.map((placeholder) => placeholder.ratio()),
                            Option.getOrThrow,
                        ),
                        1,
                        0.1,
                    );
                    assert.strictEqual(encoded.length, 1);
                },
                fingerprint: Struct.get('asset'),
            }),
        ]);
        await Oracle.scale(bench, rows);
    });
});
