import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { Face } from '@rasm/typography/font/face';
import { OpticalKerning } from '@rasm/typography/kerning/optical';
import { CharacterStyle } from '@rasm/typography/style/character';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Effect, Layer, Option, Stream } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCE_SERIF_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(16), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('OpticalKerning', (methods) => {
    methods.effect(
        'computes upright and slanted OpticalKerning across mismatched font sizes',
        Effect.fnUntraced(function* () {
            const serif = yield* Face.open(Face.Source.make({ data: SOURCE_SERIF_WOFF2 }));
            const kerner = OpticalKerning.make({ prior: Option.some({ depth: 0.25, scale: 0.5, residual: 0 }) });
            const bidi = BidiInfo.of('AV', Option.some('LTR'));
            const largeOptical = CharacterStyle.make({ size: 24, kerning: 'optical', language: Option.some('en') });
            const smallOptical = CharacterStyle.make({ size: 14, kerning: 'optical', language: Option.some('en') });
            const [upright] = yield* kerner
                .kerns(
                    bidi,
                    [
                        { span: Span.make({ start: 0, end: 1 }), face: serif, synthesis: Face.Synthesis.make({}), style: largeOptical },
                        { span: Span.make({ start: 1, end: 2 }), face: serif, synthesis: Face.Synthesis.make({}), style: smallOptical },
                    ],
                    Option.none(),
                )
                .pipe(Stream.runCollect);
            assert.isDefined(upright);
            assert.deepStrictEqual(
                upright.rows.map(({ index, length }) => ({ index, length })),
                [{ index: 1, length: 1 }],
            );
            const [slanted] = yield* kerner
                .kerns(
                    bidi,
                    [
                        { span: Span.make({ start: 0, end: 1 }), face: serif, synthesis: Face.Synthesis.make({ slant: Option.some(14) }), style: largeOptical },
                        { span: Span.make({ start: 1, end: 2 }), face: serif, synthesis: Face.Synthesis.make({ slant: Option.some(14) }), style: smallOptical },
                    ],
                    Option.none(),
                )
                .pipe(Stream.runCollect);
            assert.isDefined(slanted);
            assert.deepStrictEqual(
                slanted.rows.map(({ index, length }) => ({ index, length })),
                [{ index: 1, length: 1 }],
            );
        }),
    );
});
