import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { CharacterSets } from '@rasm/typography/font/character-sets';
import { Face } from '@rasm/typography/font/face';
import { Effect, Layer, Schema } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(8), Digest.layerWebCrypto);
const LATIN_SMALL = Array.from({ length: 26 }, (_, offset) => String.fromCodePoint(0x61 + offset));
const BENGALI_MAIN = [
    ...'\u09BC\u0985\u0986\u0987\u0988\u0989\u098A\u098B\u09E0\u098C\u09E1\u098F\u0990\u0993\u0994\u0982\u0983\u0981\u0995\u0996\u0997\u0998\u0999\u099A\u099B\u099C\u099D\u099E\u099F\u09A0\u09A1\u09A2\u09A3\u09A4\u09CE\u09A5\u09A6\u09A7\u09A8\u09AA\u09AB\u09AC\u09AD\u09AE\u09AF\u09B0\u09B2\u09B6\u09B7\u09B8\u09B9\u09BD\u09BE\u09BF\u09C0\u09C1\u09C2\u09C3\u09C4\u09E2\u09E3\u09C7\u09C8\u09CB\u09CC\u09CD\u09D7',
    '\u0995\u09CD\u09B7',
    '\u09A1\u09BC',
    '\u09A2\u09BC',
    '\u09AF\u09BC',
];

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('CharacterSets', (methods) => {
    methods.effect.each([
        { cell: 'U+10FFFF', characters: ['\u{10FFFF}'] },
        { cell: 'U+D7FF', characters: ['\u{D7FF}'] },
        { cell: 'U+E000', characters: ['\u{E000}'] },
        { cell: 'U+1F600', characters: ['\u{1F600}'] },
        { cell: '41 0x42 u+43', characters: ['ABC'] },
        { cell: 'U+0041\nU+41\n0x41', characters: ['A'] },
        { cell: 'U+0041\n\nU+0042', characters: ['A', 'B'] },
    ] as const)(
        'decodes the code point cell "$cell" into the characters $characters',
        Effect.fnUntraced(function* ({ cell, characters }) {
            assert.deepStrictEqual((yield* CharacterSets.decode(`Set\n${cell}\n`)).sets, { Set: new Set(characters) });
        }),
    );

    methods.effect(
        'decodes each header column into its own set',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual((yield* CharacterSets.decode('Latin\tGreek\nU+0041\tU+0391\n0x42 U+0041\t\n')).sets, { Latin: new Set(['A', 'BA']), Greek: new Set(['\u0391']) });
        }),
    );

    methods.effect.each([
        { cell: 'U+110000', beyond: 'the Unicode codespace' },
        { cell: 'U+D800', beyond: 'Unicode scalar values as a high surrogate' },
        { cell: 'U+DFFF', beyond: 'Unicode scalar values as a low surrogate' },
        { cell: 'U+D83D U+DE00', beyond: 'Unicode scalar values as a surrogate pair' },
        { cell: '1234567', beyond: 'six hexadecimal digits' },
        { cell: 'U+0041U+0042', beyond: 'space-separated code points' },
        { cell: 'G', beyond: 'hexadecimal digits' },
    ] as const)(
        'refuses the cell "$cell" lying beyond $beyond as a SchemaError',
        Effect.fnUntraced(function* ({ cell }) {
            assert.isTrue(Schema.isSchemaError(yield* Effect.flip(CharacterSets.decode(`Set\n${cell}\n`))));
        }),
    );

    methods.effect.each([
        { language: 'en', main: [...LATIN_SMALL, ...LATIN_SMALL.map((letter) => letter.toUpperCase())], auxiliary: false },
        { language: 'bn', main: BENGALI_MAIN, auxiliary: true },
    ] as const)(
        'reads the CLDR main exemplar characters of $language with their implied uppercase and conjunct clusters',
        Effect.fnUntraced(function* ({ language, main, auxiliary }) {
            const { sets } = yield* CharacterSets.exemplars(language);
            assert.deepStrictEqual([sets['main'], sets['auxiliary']?.has('\u09FA')], [new Set(main), auxiliary]);
        }),
    );

    methods.effect.each([
        { language: 'zz', refusal: 'no exemplar characters beyond root' },
        { language: 'not a tag!', refusal: 'a malformed BCP 47 tag' },
    ] as const)(
        'refuses exemplars for $language holding $refusal as Unsupported',
        Effect.fnUntraced(function* ({ language }) {
            assert.strictEqual((yield* Effect.flip(CharacterSets.exemplars(language))).reason._tag, 'Unsupported');
        }),
    );

    methods.effect.each([
        { characters: ['A', 'BA', '\u00E9', 'e\u0301', 'x'], covered: ['A', 'BA', '\u00E9', 'e\u0301'], missing: ['x'] },
        { characters: [], covered: [], missing: [] },
    ] as const)(
        'partitions $characters into clusters the face covers whole and the rest',
        Effect.fnUntraced(function* ({ characters, covered, missing }) {
            const { covered: held, missing: lacking } = CharacterSets.make({ sets: { Latin: new Set(characters) } }).coverage(yield* Face.open(Face.Source.make({ data: syntheticFont() })));
            assert.deepStrictEqual([held.sets, lacking.sets], [{ Latin: new Set(covered) }, { Latin: new Set(missing) }]);
        }),
    );
});
