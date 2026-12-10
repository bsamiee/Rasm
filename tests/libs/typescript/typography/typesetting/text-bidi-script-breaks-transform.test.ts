import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { assert, describe, it } from '@effect/vitest';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Breaks } from '@rasm/typography/text/breaks';
import { Direction } from '@rasm/typography/text/direction';
import { ScriptRun } from '@rasm/typography/text/script';
import { Span } from '@rasm/typography/text/span';
import { Words } from '@rasm/typography/text/words';
import { Array, Effect, Function, Layer, Option, Order, Result, Schema, Struct } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUIRE = createRequire(import.meta.url);
const INTER_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'));
const FACE_LAYER = Layer.provideMerge(Face.layer(16), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/typography BidiInfo, Direction, and Span', () => {
    it('computes UAX #9 base direction, isolates, overrides, L1 line-end reset, and UTF-16 visual order', () => {
        assert.strictEqual(BidiInfo.base('hello'), 'LTR');
        assert.strictEqual(BidiInfo.base('مرحبا hello'), 'RTL');
        assert.strictEqual(BidiInfo.base('\u{2068}مرحبا\u{2069} hello'), 'LTR');
        assert.strictEqual(BidiInfo.base('12345'), 'LTR');

        const mixed = BidiInfo.of('abc مرحبا   عالم abc', Option.some('LTR'));
        assert.strictEqual(mixed.base(), 'LTR');
        assert.strictEqual(mixed.baseLevel(), 0);
        assert.deepStrictEqual(mixed.levels.slice(9, 12), [1, 1, 1]);
        assert.deepStrictEqual(mixed.line(Span.make({ start: 0, end: 12 })).slice(-3), [0, 0, 0]);

        const overridden = BidiInfo.of('abcd', Option.some('LTR'), [{ span: Span.make({ start: 1, end: 3 }), direction: 'RTL' }]);
        assert.strictEqual(overridden.directionAt(0), 'LTR');
        assert.strictEqual(overridden.directionAt(1), 'RTL');
        assert.strictEqual(overridden.directionAt(2), 'RTL');
        assert.strictEqual(overridden.directionAt(3), 'LTR');
        assert.deepStrictEqual(overridden.visual(Span.of('abcd')), [0, 2, 1, 3]);

        const astral = BidiInfo.of('\u{1F600} مرحبا', Option.some('LTR'));
        assert.strictEqual(astral.levels.length, astral.text.length);
        assert.strictEqual(astral.levels[0], 0);
        assert.strictEqual(astral.levels[1], 0);
        assert.strictEqual(astral.directionAt(3), 'RTL');

        const multiParagraph = BidiInfo.of('hello\u{2029}مرحبا', Option.none());
        assert.strictEqual(multiParagraph.paragraphs.length, 2);
        const [firstParagraph, secondParagraph] = multiParagraph.paragraphs;
        assert.isDefined(secondParagraph);
        assert.strictEqual(Direction.ofLevel(firstParagraph.level), 'LTR');
        assert.strictEqual(Direction.ofLevel(secondParagraph.level), 'RTL');
    });

    it.prop(
        'preserves exact UTF-16 length and permutation bijectivity in BidiInfo.visual',
        { text: Schema.String.check(Schema.isPattern(/^[a-z \u{0627}-\u{064A}0-9]{1,24}$/u)) },
        ({ text }) => {
            const info = BidiInfo.of(text, Option.none());
            const visual = info.visual(Span.of(text));
            assert.strictEqual(info.levels.length, text.length);
            assert.strictEqual(visual.length, text.length);
            assert.deepStrictEqual(Array.sort(visual, Order.Number), Array.makeBy(text.length, Function.identity));
        },
        { arbitrary: { seed: 4301 } },
    );

    it('merges adjacent identical runs in Span.sliceRuns and computes Span.hull and intersection', () => {
        const sliced = Span.make({ start: 2, end: 8 }).sliceRuns([
            { text: 'abc', tag: 1 },
            { text: 'def', tag: 1 },
            { text: 'ghi', tag: 2 },
        ]);
        assert.deepStrictEqual(
            sliced.map(({ text, tag, span }) => ({ text, tag, start: span.start, end: span.end })),
            [
                { text: 'cdef', tag: 1, start: 2, end: 6 },
                { text: 'gh', tag: 2, start: 6, end: 8 },
            ],
        );
        const first = Span.make({ start: 1, end: 5 });
        const second = Span.make({ start: 3, end: 9 });
        assert.deepStrictEqual(Span.hull([first, second]), Span.make({ start: 1, end: 9 }));
        assert.deepStrictEqual(Option.getOrUndefined(first.intersection(second)), Span.make({ start: 3, end: 5 }));
        assert.isTrue(Option.isNone(Span.make({ start: 0, end: 2 }).intersection(Span.make({ start: 2, end: 4 }))));
    });
});

describe('@rasm/typography ScriptRun, Words, Breaks, and locale text transforms', () => {
    it('partitions UAX #24 script runs with paired bracket inheritance and spacing categories', () => {
        const sample = 'Hello (مرحبا) 東京 ภาษาไทย';
        const runs = ScriptRun.of(sample);
        assert.deepStrictEqual(
            runs.map(({ code, spacing, span }) => ({ code, spacing, text: span.slice(sample) })),
            [
                { code: 'Latn', spacing: 'other', text: 'Hello (' },
                { code: 'Arab', spacing: 'cursive', text: 'مرحبا' },
                { code: 'Latn', spacing: 'other', text: ') ' },
                { code: 'Hani', spacing: 'block', text: '東京 ' },
                { code: 'Thai', spacing: 'clustered', text: 'ภาษาไทย' },
            ],
        );
    });

    it.effect(
        'segments words and breaks with Unicode 17, lazy SEA dictionaries, and Liang hyphenation across NFD marks',
        Effect.fnUntraced(function* () {
            const latinDict = yield* Words.dictionaries('Hello world');
            const thaiDict = yield* Words.dictionaries('ภาษาไทยง่ายนิดเดียว');
            assert.isTrue(Option.isNone(latinDict));
            assert.isTrue(Option.isSome(thaiDict));

            const thaiWords = Words.of('ภาษาไทยง่ายนิดเดียว', [{ span: Span.of('ภาษาไทยง่ายนิดเดียว'), language: Option.some('th') }], thaiDict);
            assert.deepStrictEqual(
                thaiWords.words.map(({ span }) => span.slice(thaiWords.text)),
                ['ภาษา', 'ไทย', 'ง่าย', 'นิด', 'เดียว'],
            );

            const softText = 'hy\u{AD}phen';
            const noneBreaks = yield* Breaks.of(softText, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'none' }, [{ span: Span.of(softText), language: Option.some('en') }]);
            const manualBreaks = yield* Breaks.of(softText, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'manual' }, [{ span: Span.of(softText), language: Option.some('en') }]);
            assert.isFalse(noneBreaks.breaks.some(Breaks.Break.$is('Hyphenation')));
            assert.isTrue(manualBreaks.breaks.some((point) => Breaks.Break.$is('Hyphenation')(point) && point.explicit && point.offset === 3));

            const autoText = 'repre\u{0301}sentation';
            const autoBreaks = yield* Breaks.of(autoText, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'auto' }, [{ span: Span.of(autoText), language: Option.some('fr') }]);
            const hyphenOffsets = autoBreaks.breaks.filter(Breaks.Break.$is('Hyphenation')).map(Struct.get('offset'));
            assert.isAbove(hyphenOffsets.length, 0);
            const nfc = autoText.normalize('NFC');
            const normalized = yield* Breaks.of(nfc, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'auto' }, [{ span: Span.of(nfc), language: Option.some('fr') }]);
            const normalizedOffsets = normalized.breaks.filter(Breaks.Break.$is('Hyphenation')).map(Struct.get('offset'));
            assert.deepStrictEqual(
                hyphenOffsets,
                normalizedOffsets.map((at) => (at <= 4 ? at : at + 1)),
            );
        }),
    );

    it.each([
        { fullWidth: true, fullSizeKana: false },
        { fullWidth: false, fullSizeKana: true },
    ])('rejects either width or kana transform combined with math-auto (%j)', (transform) => {
        const decode = Schema.decodeUnknownResult(CharacterStyle.fields.transform);
        assert.isTrue(Result.isSuccess(decode({ case: 'uppercase', ...transform })));
        assert.isTrue(Result.isSuccess(decode({ case: 'math-auto', fullWidth: false, fullSizeKana: false })));
        assert.isTrue(Result.isFailure(decode({ case: 'math-auto', ...transform })));
    });

    it.layer(FACE_LAYER, { excludeTestServices: true })('text transforms via Paragraph.of', (methods) => {
        methods.effect.each([
            { label: 'Turkish uppercase i', text: 'i', language: 'tr', transform: { case: 'uppercase' as const, fullWidth: false, fullSizeKana: false }, expected: '\u{0130}' },
            { label: 'Greek final sigma', text: 'ΟΔΟΣ', language: 'el', transform: { case: 'lowercase' as const, fullWidth: false, fullSizeKana: false }, expected: 'οδος' },
            { label: 'German eszett expansion', text: 'straße!', language: 'de', transform: { case: 'uppercase' as const, fullWidth: false, fullSizeKana: false }, expected: 'STRASSE!' },
            { label: 'Dutch IJ digraph capitalize', text: 'ijssel', language: 'nl', transform: { case: 'capitalize' as const, fullWidth: false, fullSizeKana: false }, expected: 'IJssel' },
            { label: 'math-auto italic x', text: 'x', language: 'en', transform: { case: 'math-auto' as const, fullWidth: false, fullSizeKana: false }, expected: '\u{1D465}' },
            { label: 'full-width ASCII', text: 'ab', language: 'ja', transform: { case: 'none' as const, fullWidth: true, fullSizeKana: false }, expected: 'ａｂ' },
            { label: 'full-size Kana', text: 'ぁぃ', language: 'ja', transform: { case: 'none' as const, fullWidth: false, fullSizeKana: true }, expected: 'あい' },
        ] as const)(
            'transforms $label and maintains source offsets',
            Effect.fnUntraced(function* ({ text, language, transform, expected }) {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const paragraph = yield* Paragraph.of(text, ParagraphStyle.make({}), [
                    Paragraph.Styled.Text({
                        span: Span.of(text),
                        style: CharacterStyle.make({ language: Option.some(language), transform }),
                        font: FontStack.of([inter]),
                    }),
                ]);
                assert.strictEqual(paragraph.text, expected);
                assert.strictEqual(paragraph.offset(0), 0);
                assert.strictEqual(paragraph.offset(text.length), expected.length);
            }),
        );

        methods.effect(
            'shifts post-expansion source offsets accurately for German eszett',
            Effect.fnUntraced(function* () {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const paragraph = yield* Paragraph.of('straße!', ParagraphStyle.make({}), [
                    Paragraph.Styled.Text({
                        span: Span.of('straße!'),
                        style: CharacterStyle.make({ language: Option.some('de'), transform: { case: 'uppercase', fullWidth: false, fullSizeKana: false } }),
                        font: FontStack.of([inter]),
                    }),
                ]);
                assert.strictEqual(paragraph.text, 'STRASSE!');
                assert.strictEqual(paragraph.offset(5), 6);
                assert.strictEqual(paragraph.offset(6), 7);
            }),
        );
    });
});
