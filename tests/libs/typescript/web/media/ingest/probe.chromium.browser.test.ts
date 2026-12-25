import { assert, it } from '@effect/vitest';
import { probe } from '@rasm/web-media/ingest/probe';
import { Rendition } from '@rasm/web-media/rendition';
import { Effect } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const IMAGE_HEADER_END = 33;
const options = { ladder: Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 8, maximum: 8 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/png' }] }), concurrency: 1, buckets: 1 } as const;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { profile: 'no color chunk', chunk: [], dynamicRange: { _tag: 'Standard' } },
    { profile: 'a BT.2100 PQ color chunk', chunk: [0, 0, 0, 4, ...new TextEncoder().encode('cICP'), 9, 16, 0, 1, 77, 35, 35, 254], dynamicRange: { _tag: 'High', transfer: 'pq' } },
] as const)(
    'reads $dynamicRange._tag dynamic range from a PNG with $profile',
    Effect.fnUntraced(function* ({ chunk, dynamicRange }) {
        const { canvas } = yield* Effect.fromNullishOr(new OffscreenCanvas(8, 4).getContext('2d'));
        const png = yield* Effect.promise(() => canvas.convertToBlob());
        const { asset } = yield* probe(new File([png.slice(0, IMAGE_HEADER_END), Uint8Array.from(chunk), png.slice(IMAGE_HEADER_END)], 'photo.png', { type: png.type }), options);

        assert.deepInclude(asset, { kind: 'image', dynamicRange });
    }),
);
