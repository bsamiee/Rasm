import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { OpticalKerning } from '@rasm/typography/kerning/optical';
import { CharacterStyle } from '@rasm/typography/style/character';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Effect, Layer, Option, Stream } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOWERCASE = [
    { name: 'o', unicode: 0x6f, advance: 500, left: 50, right: 450, top: 500 },
    { name: 'x', unicode: 0x78, advance: 500, left: 50, right: 450, top: 500 },
];
const REFERENCED = Face.Source.make({
    data: syntheticFont({
        glyphs: [...LOWERCASE, { name: 'n', unicode: 0x6e, advance: 500, left: 50, right: 450, top: 500 }, { name: 'H', unicode: 0x48, advance: 750, left: 100, right: 650, top: 750 }, { name: 'O', unicode: 0x4f, advance: 750, left: 100, right: 650, top: 750 }],
    }),
});
const UNREFERENCED = Face.Source.make({ data: syntheticFont({ glyphs: LOWERCASE }) });
const PRIOR = { depth: 0.25, scale: 0.5, residual: 0 };
const FACE_LAYER = Layer.provideMerge(Face.layer(2), Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const kerned = (face: Face, kerning: 'optical' | 'metrics', prior: Option.Option<typeof PRIOR>) =>
    OpticalKerning.make({ prior })
        .kerns(BidiInfo.of('xo', Option.some('LTR')), [{ span: Span.make({ start: 0, end: 2 }), face, synthesis: Face.Synthesis.make({}), style: CharacterStyle.make({ size: 20, kerning, language: Option.some('en') }) }], Option.none())
        .pipe(Stream.runCollect);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('OpticalKerning', (methods) => {
    methods.effect(
        'calibrates a face with no kerned pairs from the prior, its depth in x-heights, and adds nothing between rectangles of equal sidebearings',
        Effect.fnUntraced(function* () {
            const face = yield* Face.open(REFERENCED);
            assert.deepStrictEqual(yield* kerned(face, 'optical', Option.some(PRIOR)), [{ span: Span.make({ start: 0, end: 2 }), rows: [], across: 0, calibrated: [{ face, script: 'Latn', language: 'en-Latn', pairs: 0, ...PRIOR }] }]);
        }),
    );

    methods.effect.each([
        { missing: 'kerned pairs and a prior', source: REFERENCED, prior: Option.none() },
        { missing: 'the n, o, H, and O references', source: UNREFERENCED, prior: Option.some(PRIOR) },
    ])(
        'refuses optical kerning as unsupported for a face missing $missing',
        Effect.fnUntraced(function* ({ source, prior }) {
            const face = yield* Face.open(source);
            assert.strictEqual((yield* Effect.flip(kerned(face, 'optical', prior))).reason._tag, 'Unsupported');
        }),
    );

    methods.effect(
        'leaves a run kerned by font metrics uncalibrated, even in a face that refuses optical kerning',
        Effect.fnUntraced(function* () {
            const face = yield* Face.open(UNREFERENCED);
            assert.deepStrictEqual(yield* kerned(face, 'metrics', Option.none()), [{ span: Span.make({ start: 0, end: 2 }), rows: [], across: 0, calibrated: [] }]);
        }),
    );
});
