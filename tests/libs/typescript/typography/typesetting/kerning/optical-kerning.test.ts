import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Paragraph } from '@rasm/typesetting/paragraph';
import type { CharacterStyle } from '@rasm/typesetting/style/character';
import { Span } from '@rasm/typesetting/text/span';
import { Effect, Option, Predicate } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const SOURCE_SERIF = readFileSync(new URL(import.meta.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2')));
const NASKH = readFileSync(new URL(import.meta.resolve('@fontsource-variable/noto-naskh-arabic/files/noto-naskh-arabic-arabic-wght-normal.woff2')));
const LOWERCASE = [
    { name: 'o', unicode: 0x6f, advance: 500, left: 50, right: 450, top: 500 },
    { name: 'x', unicode: 0x78, advance: 500, left: 50, right: 450, top: 500 },
];
const REFERENCED = sampleFont({ glyphs: [...LOWERCASE, { name: 'n', unicode: 0x6e, advance: 500, left: 50, right: 450, top: 500 }, { name: 'H', unicode: 0x48, advance: 750, left: 100, right: 650, top: 750 }, { name: 'O', unicode: 0x4f, advance: 750, left: 100, right: 650, top: 750 }] });
const UNREFERENCED = sampleFont({ glyphs: LOWERCASE });
const PRIOR = { depth: 0.25, scale: 0.5, residual: 0 };

const kerned = Effect.fnUntraced(function* (font: Uint8Array, kerning: (typeof CharacterStyle.Kerning)['Encoded']) {
    const face = yield* FontLoader.use((loader) => loader.open(font));
    const { kerning: runs } = yield* Paragraph.of('xo', { families: [[face]], character: { size: 20, language: 'en', kerning }, paragraph: { direction: 'LTR' } });
    return { face, runs };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('optical kerning', (methods) => {
    methods.effect(
        'calibrates a face with no kerned pairs from the prior, its depth in x-heights, and adds nothing between rectangles of equal sidebearings',
        Effect.fnUntraced(function* () {
            const { face, runs } = yield* kerned(REFERENCED, { _tag: 'Optical', prior: PRIOR });
            assert.deepStrictEqual(runs, [{ span: Span.of('xo'), rows: [], unplacedCount: 0, calibrated: [{ face, script: 'Latn', language: 'en-Latn', pairs: 0, ...PRIOR }] }]);
        }),
    );

    methods.effect.each([
        { missing: 'kerned pairs and a prior', font: REFERENCED, kerning: { _tag: 'Optical' as const } },
        { missing: 'the n, o, H, and O references', font: UNREFERENCED, kerning: { _tag: 'Optical' as const, prior: PRIOR } },
    ])(
        'refuses optical kerning as unsupported for a face missing $missing',
        Effect.fnUntraced(function* ({ font, kerning }) {
            const failure = yield* Effect.flip(kerned(font, kerning));
            assert.strictEqual(failure._tag === 'TypesettingError' ? failure.reason._tag : failure._tag, 'Unsupported');
        }),
    );

    methods.effect(
        'leaves a run kerned by font metrics uncalibrated, even in a face that refuses optical kerning',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual((yield* kerned(UNREFERENCED, { _tag: 'Metrics' })).runs, []);
        }),
    );

    methods.effect(
        'keeps the pairs a serif face kerns itself and tightens the f after an o it leaves open, at its place in a source whose spaces collapse',
        Effect.fnUntraced(function* () {
            const source = 'A   WAVE of  AVIATION';
            const face = yield* FontLoader.use((loader) => loader.open(SOURCE_SERIF));
            const { kerning } = yield* Paragraph.of(source, { families: [[face]], character: { size: 20, language: 'en', kerning: { _tag: 'Optical' } } });
            const [row] = yield* Effect.fromOption(
                Option.liftPredicate(
                    kerning.flatMap(({ rows }) => rows),
                    Predicate.isTupleOf(1),
                ),
            );
            assert.strictEqual(row.index, source.indexOf('of') + 1);
            assert.closeTo(row.kerning, -0.018, 0.005);
            assert.isBelow(face.at().kerning('AV')(Span.between(0, 1), Span.between(1, 2)), -0.1);
        }),
    );

    methods.effect(
        'kerns the letters after the unjoined ones of a Persian word and leaves joined letters alone',
        Effect.fnUntraced(function* () {
            const source = 'در آزادراه';
            const face = yield* FontLoader.use((loader) => loader.open(NASKH));
            const { kerning } = yield* Paragraph.of(source, { families: [[face]], character: { size: 20, language: 'fa', kerning: { _tag: 'Optical' } } });
            const places = kerning.flatMap(({ rows }) => rows.map(({ index }) => source[index - 1]));
            assert.isNotEmpty(places);
            assert.isTrue(places.every((letter) => letter !== undefined && 'دآزار'.includes(letter)));
        }),
    );
});
