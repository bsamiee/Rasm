import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { Array, Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('AAT layout tables', (methods) => {
    methods.effect.each([
        { label: 'format 0 simple array', lookup: [0, 0, 20, 0, 0], boundsOffset: 20 },
        { label: 'format 2 segment single', lookup: [2, 6, 1, 6, 0, 0, 1, 1, 32], boundsOffset: 32 },
        { label: 'format 4 segment array', lookup: [4, 6, 1, 6, 0, 0, 1, 1, 18, 36], boundsOffset: 36 },
        { label: 'format 6 single table', lookup: [6, 4, 1, 4, 0, 0, 1, 32], boundsOffset: 32 },
        { label: 'format 8 trimmed array', lookup: [8, 1, 1, 24], boundsOffset: 24 },
        { label: 'format 10 extended array', lookup: [10, 2, 1, 1, 24], boundsOffset: 24 },
    ] as const)(
        'parses AAT opbd lookup $label through face.layout.opticalBound',
        Effect.fnUntraced(function* ({ lookup, boundsOffset }) {
            const header = [1, 0, 0, ...lookup];
            const face = yield* Face.open(Face.Source.make({ data: syntheticFont({}, { tables: { opbd: [...header, ...Array.makeBy(boundsOffset / 2 - header.length, () => 0), 25, 0, 30, 0] } }) }));
            assert.strictEqual(Option.getOrUndefined(face.layout.opticalBound(face.font, 1, 'left')), 0.025);
            assert.strictEqual(Option.getOrUndefined(face.layout.opticalBound(face.font, 1, 'right')), -0.03);
        }),
    );

    methods.effect(
        'parses AAT lcar carets through face.layout.ligatureCarets',
        Effect.fnUntraced(function* () {
            const face = yield* Face.open(Face.Source.make({ data: syntheticFont({}, { tables: { lcar: [1, 0, 0, 8, 1, 1, 16, 0, 2, 250, 500] } }) }));
            assert.deepStrictEqual(face.layout.ligatureCarets(face.font, 1), [0.25, 0.5]);
        }),
    );
});
