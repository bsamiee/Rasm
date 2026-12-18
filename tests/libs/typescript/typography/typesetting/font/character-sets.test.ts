import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { CharacterSets } from '@rasm/typography/font/character-sets';
import { Face } from '@rasm/typography/font/face';
import { Effect, Layer } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('CharacterSets coverage and exemplars', (methods) => {
    methods.effect(
        'decodes character sets, evaluates face coverage, and loads locale exemplars',
        Effect.fnUntraced(function* () {
            const probe = yield* Face.open(Face.Source.make({ data: syntheticFont() }));
            const decodedSets = yield* CharacterSets.decode('Latin\tMissing\nU+0041\tU+10FFFD\n0x42 U+0041 \t\n');
            const { covered, missing } = decodedSets.coverage(probe);
            const coveredLatin = covered.sets['Latin'];
            const missingSet = missing.sets['Missing'];
            assert.isDefined(coveredLatin);
            assert.isDefined(missingSet);
            assert.deepStrictEqual([...coveredLatin], ['A', 'BA']);
            assert.deepStrictEqual([...missingSet], ['\u{10FFFD}']);

            const exemplars = yield* CharacterSets.exemplars('en');
            const mainExemplars = exemplars.sets['main'];
            assert.isDefined(mainExemplars);
            assert.isTrue(mainExemplars.has('a'));
        }),
    );
});
