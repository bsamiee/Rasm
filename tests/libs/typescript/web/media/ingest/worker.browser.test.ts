import { assert, layer } from '@effect/vitest';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Rendition } from '@rasm/web-media/rendition';
import { Effect, Layer } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const options = { ladder: Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 160, maximum: 160 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/webp', quality: 0.9 }] }), concurrency: 1, buckets: 1 } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effect(IngestWorker, IngestWorker.make), { excludeTestServices: true })('ingest worker', (it) => {
    it.effect(
        'returns a photo and its smaller rendition from the worker',
        Effect.fnUntraced(function* () {
            const context = yield* Effect.fromNullishOr(new OffscreenCanvas(1600, 1200).getContext('2d'));
            const png = yield* Effect.promise(() => context.canvas.convertToBlob());
            const ingest = yield* IngestWorker;
            const { asset, encoded } = yield* ingest.probe(new File([png], 'drawing.png', { type: png.type }), options);

            assert.include(asset, { kind: 'image', mime: 'image/png', width: 1600, height: 1200 });
            assert.deepStrictEqual(
                encoded.map(({ rendition, blob }) => [rendition.width, rendition.height, rendition.mime, blob.type]),
                [[160, 120, 'image/webp', 'image/webp']],
            );
        }),
    );

    it.effect(
        'carries a refusal back with its reason and subject',
        Effect.fnUntraced(function* () {
            const ingest = yield* IngestWorker;
            const refused = yield* Effect.flip(ingest.probe(new File(['text'], 'sheet.pdf', { type: 'application/pdf' }), options));

            assert.deepInclude(refused, { reason: { _tag: 'Unsupported' }, subject: 'sheet.pdf' });
        }),
    );
});
