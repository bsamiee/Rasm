import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { FontFallback } from '@rasm/typography/font/fallback';
import { Effect, ErrorReporter, Layer } from 'effect';
import { Digest } from 'effect/crypto';

// --- [FIXTURES] ------------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('FontFallback overrides', (methods) => {
    methods.effect(
        'solves FontFallback size-adjust and vertical metric overrides and rejects unmapped text',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const probe = yield* Face.open(Face.Source.make({ data: syntheticFont() }));
            const local = yield* Face.open(
                Face.Source.make({
                    data: syntheticFont({
                        family: 'FallbackProbe',
                        glyphs: [
                            { name: 'A', unicode: 0x41, advance: 300, right: 250, top: 700 },
                            { name: 'B', unicode: 0x42, advance: 450, right: 400, top: 700 },
                        ],
                    }),
                }),
            );
            const fallback = yield* FontFallback.of(probe, local, { language: 'en', text: 'AB', size: 16 });
            assert.strictEqual(fallback.sizeAdjust, 1.6);
            const { ascender, descender, lineGap } = probe.metrics.extents.horizontal;
            assert.closeTo(fallback.ascentOverride * fallback.sizeAdjust, ascender, 1e-6);
            assert.closeTo(fallback.descentOverride * fallback.sizeAdjust, -descender, 1e-6);
            assert.closeTo(fallback.lineGapOverride * fallback.sizeAdjust, lineGap, 1e-6);

            const unmapped = yield* Effect.flip(FontFallback.of(inter, probe, { language: 'en', text: 'xyz', size: 16 }));
            assert.deepStrictEqual([unmapped.reason._tag, unmapped[ErrorReporter.severity], unmapped[ErrorReporter.ignore]], ['Unmapped', 'Info', true]);
        }),
    );
});
