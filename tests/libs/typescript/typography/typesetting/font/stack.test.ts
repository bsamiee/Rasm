import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('FontStack matching and runs', (methods) => {
    methods.effect(
        'matches CSS Fonts 4 FontStack families, computes synthesis, splits fallback runs, and reports missing code points',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const probe = yield* Face.open(Face.Source.make({ data: syntheticFont() }));

            const stack = FontStack.of([probe], [inter]);
            const [firstMatch, secondMatch] = stack.match(CharacterStyle.make({ weight: 700, slope: { _tag: 'Oblique', angle: 14 } }));
            assert.isDefined(secondMatch);
            assert.isTrue(firstMatch.synthesis.bold);
            assert.strictEqual(Option.getOrUndefined(firstMatch.synthesis.slant), 14);
            assert.isFalse(secondMatch.synthesis.bold);

            const runs = stack.runs('Axyz', CharacterStyle.make({}));
            assert.strictEqual(runs.length, 2);
            const [firstRun, secondRun] = runs;
            assert.isDefined(firstRun);
            assert.isDefined(secondRun);
            assert.strictEqual(firstRun.face, probe);
            assert.strictEqual(secondRun.face, inter);
            assert.deepStrictEqual(stack.missing('A\u{10FFFD}', CharacterStyle.make({})), ['\u{10FFFD}']);
        }),
    );
});
