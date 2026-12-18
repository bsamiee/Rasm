import { assert, it } from '@effect/vitest';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Rendition } from '@rasm/web-media/rendition';
import { Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const paintSplitCanvas = Effect.fnUntraced(function* ({ width, height, topColor, bottomColor }: { readonly width: number; readonly height: number; readonly topColor: string; readonly bottomColor: string }) {
    const canvas = new OffscreenCanvas(width, height);
    const context = yield* Effect.fromNullishOr(canvas.getContext('2d', { colorSpace: 'srgb' }));
    context.fillStyle = topColor;
    context.fillRect(0, 0, width, Math.floor(height / 2));
    context.fillStyle = bottomColor;
    context.fillRect(0, Math.floor(height / 2), width, height - Math.floor(height / 2));
    return canvas;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'probes PNG in a scoped worker',
    Effect.fnUntraced(function* () {
        const sourceCanvas = yield* paintSplitCanvas({ width: 1600, height: 1200, topColor: 'rgb(220, 20, 40)', bottomColor: 'rgb(20, 80, 220)' });
        const ingest = yield* IngestWorker.make;
        const png = yield* Effect.promise(() => sourceCanvas.convertToBlob());
        const ingested = yield* ingest.probe(new File([png], 'drawing.png', { type: png.type }), {
            ladder: Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 160, maximum: 160 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/webp', quality: 0.9 }] }),
            concurrency: 1,
            buckets: 1,
        });
        assert.include(ingested.asset, { kind: 'image', mime: 'image/png', width: 1600, height: 1200 });
        assert.deepStrictEqual(
            ingested.encoded.map(({ rendition }) => [rendition.width, rendition.height, rendition.mime]),
            [[160, 120, 'image/webp']],
        );
    }, Effect.scoped),
);
