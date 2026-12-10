import { assert, describe, it } from '@effect/vitest';
import { CharacterStyle } from '@rasm/typography/style/character';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Breaks } from '@rasm/typography/text/breaks';
import { CharacterClass } from '@rasm/typography/text/character-class';
import { Direction } from '@rasm/typography/text/direction';
import { Joining } from '@rasm/typography/text/joining';
import { ScriptRun } from '@rasm/typography/text/script';
import { Span } from '@rasm/typography/text/span';
import { TextTransform } from '@rasm/typography/text/transform';
import { Words } from '@rasm/typography/text/words';
import { Array, Effect, Option, Result, Schema, Struct } from 'effect';
import { JoiningType } from 'icu';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/typography BidiInfo, Direction, and Span', () => {
    it('computes UAX #9 base direction, isolates, overrides, L1 line-end reset, and UTF-16 visual order', () => {
        assert.strictEqual(BidiInfo.base('hello'), 'LTR');
        assert.strictEqual(BidiInfo.base('مرحبا hello'), 'RTL');
        assert.strictEqual(BidiInfo.base('\u{2068}مرحبا\u{2069} hello'), 'LTR');
        assert.strictEqual(BidiInfo.base('12345'), 'LTR');

        const mixed = BidiInfo.of('abc مرحبا   ', Option.some('LTR'));
        assert.strictEqual(mixed.base(), 'LTR');
        assert.strictEqual(mixed.baseLevel(), 0);
        const lineLevels = mixed.line(Span.of(mixed.text));
        assert.strictEqual(lineLevels.at(-1), 0);
        assert.strictEqual(lineLevels.at(-2), 0);
        assert.strictEqual(lineLevels.at(-3), 0);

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
        assert.strictEqual(Direction.ofLevel(multiParagraph.paragraphs[0].level), 'LTR');
        assert.strictEqual(Direction.ofLevel(multiParagraph.paragraphs[1]?.level ?? 0), 'RTL');
    });

    it.prop(
        'preserves exact UTF-16 length and permutation bijectivity in BidiInfo.visual',
        { text: Schema.String.check(Schema.isPattern(/^[a-z \u{0627}-\u{064A}0-9]{1,24}$/u)) },
        ({ text }) => {
            const info = BidiInfo.of(text, Option.none());
            const visual = info.visual(Span.of(text));
            assert.strictEqual(info.levels.length, text.length);
            assert.strictEqual(visual.length, text.length);
            assert.deepStrictEqual(
                visual.toSorted((a, b) => a - b),
                Array.range(0, text.length - 1),
            );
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
        const a = Span.make({ start: 1, end: 5 });
        const b = Span.make({ start: 3, end: 9 });
        assert.deepStrictEqual(Span.hull([a, b]), Span.make({ start: 1, end: 9 }));
        assert.deepStrictEqual(Option.getOrUndefined(a.intersection(b)), Span.make({ start: 3, end: 5 }));
        assert.isTrue(Option.isNone(Span.make({ start: 0, end: 2 }).intersection(Span.make({ start: 2, end: 4 }))));
    });
});

describe('@rasm/typography ScriptRun, Joining, Words, Breaks, CharacterClass, and TextTransform', () => {
    it('partitions UAX #24 script runs with paired bracket inheritance, 32-depth cap, and spacing categories', () => {
        const runs = ScriptRun.of('Hello (مرحبا) 東京 ภาษาไทย');
        assert.deepStrictEqual(
            runs.map(({ code, spacing, span }) => ({ code, spacing, text: span.slice('Hello (مرحبا) 東京 ภาษาไทย') })),
            [
                { code: 'Latn', spacing: 'other', text: 'Hello (' },
                { code: 'Arab', spacing: 'cursive', text: 'مرحبا' },
                { code: 'Latn', spacing: 'other', text: ') ' },
                { code: 'Hani', spacing: 'block', text: '東京 ' },
                { code: 'Thai', spacing: 'clustered', text: 'ภาษาไทย' },
            ],
        );

        const deep = `${'('.repeat(40)}مرحبا${')'.repeat(40)}`;
        const deepRuns = ScriptRun.of(deep);
        assert.strictEqual(deepRuns.map((run) => run.span.length).reduce((sum, n) => sum + n, 0), deep.length);
    });

    it('detects cursive joins across transparent marks, splits on right-joining Alif, and resolves script extenders', () => {
        const word = 'سَلام';
        const joins = Joining.joins(word, Span.of(word));
        assert.deepStrictEqual(
            joins.map((span) => span.slice(word)),
            ['سَلا', 'م'],
        );
        assert.strictEqual(Option.getOrUndefined(Joining.extender('Arab')), 0x06_40);
        assert.isTrue(Option.isNone(Joining.extender('Latn')));
        assert.isTrue(Result.isSuccess(Schema.decodeResult(Joining.Group)('Seen')));
        assert.isTrue(Result.isFailure(Schema.decodeResult(Joining.Group)('NotAGroup')));
        assert.isAbove(Joining.letters(JoiningType.DualJoining).length, 20);
    });

    it.effect(
        'segments words and breaks with Unicode 17, lazy SEA dictionaries, and Liang hyphenation across NFD marks',
        Effect.fnUntraced(function* () {
            const latinDict = yield* Words.dictionaries('Hello world');
            const thaiDict = yield* Words.dictionaries('ภาษาไทยง่ายนิดเดียว');
            assert.isTrue(Option.isNone(latinDict));
            assert.isTrue(Option.isSome(thaiDict));

            const thaiWords = Words.of('ภาษาไทยง่ายนิดเดียว', [{ span: Span.of('ภาษาไทยง่ายนิดเดียว'), language: Option.some('th') }], thaiDict);
            assert.isAbove(thaiWords.words.length, 2);

            const softText = 'hy\u{AD}phen';
            const noneBreaks = yield* Breaks.of(softText, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'none' }, [{ span: Span.of(softText), language: Option.some('en') }]);
            const manualBreaks = yield* Breaks.of(softText, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'manual' }, [{ span: Span.of(softText), language: Option.some('en') }]);
            assert.isFalse(noneBreaks.breaks.some(Breaks.Break.$is('Hyphenation')));
            assert.isTrue(manualBreaks.breaks.some((point) => Breaks.Break.$is('Hyphenation')(point) && point.explicit && point.offset === 3));

            const autoText = 'repre\u{0301}sentation';
            const autoBreaks = yield* Breaks.of(autoText, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'auto' }, [{ span: Span.of(autoText), language: Option.some('fr') }]);
            const hyphenOffsets = autoBreaks.breaks.filter(Breaks.Break.$is('Hyphenation')).map(Struct.get('offset'));
            assert.isAbove(hyphenOffsets.length, 0);
            assert.isTrue(hyphenOffsets.every((at) => at > 0 && at < autoText.length && autoText.charCodeAt(at) !== 0x03_01));
        }),
    );

    it('classifies CJK and Latin CharacterClass values including enclosing marks and ink-based reclassification', () => {
        assert.strictEqual(CharacterClass.of('\u{3000}'), 'ideographic-space');
        assert.strictEqual(CharacterClass.of('\u{30FB}'), 'middle-dot');
        assert.strictEqual(CharacterClass.of('\u{FF1A}'), 'colon');
        assert.strictEqual(CharacterClass.of('\u{3002}'), 'dot');
        assert.strictEqual(CharacterClass.of('「'), 'opening');
        assert.strictEqual(CharacterClass.of('」'), 'closing');
        assert.strictEqual(CharacterClass.of('漢'), 'ideograph');
        assert.strictEqual(CharacterClass.of('A'), 'letter');
        assert.strictEqual(CharacterClass.of('7'), 'numeral');
        assert.strictEqual(CharacterClass.of('A\u{20DD}'), 'other');
        assert.strictEqual(CharacterClass.of('「', { ink: Option.some({ advance: 1000, left: 100, right: 400 }) }), 'narrow-opening');
        assert.strictEqual(CharacterClass.of('「', { ink: Option.some({ advance: 1000, left: 600, right: 900 }) }), 'opening');
    });

    it('transforms text across Turkish, Greek, German, Dutch, fullWidth, fullSizeKana, and math-auto while maintaining source offsets', () => {
        const cases = [
            { text: 'i', language: 'tr', transform: { case: 'uppercase' as const, fullWidth: false, fullSizeKana: false }, expected: '\u{0130}' },
            { text: 'ΟΔΟΣ', language: 'el', transform: { case: 'lowercase' as const, fullWidth: false, fullSizeKana: false }, expected: 'οδος' },
            { text: 'straße', language: 'de', transform: { case: 'uppercase' as const, fullWidth: false, fullSizeKana: false }, expected: 'STRASSE' },
            { text: 'ijssel', language: 'nl', transform: { case: 'capitalize' as const, fullWidth: false, fullSizeKana: false }, expected: 'IJssel' },
            { text: 'x', language: 'en', transform: { case: 'math-auto' as const, fullWidth: false, fullSizeKana: false }, expected: '\u{1D465}' },
            { text: 'ab', language: 'ja', transform: { case: 'none' as const, fullWidth: true, fullSizeKana: false }, expected: 'ａｂ' },
            { text: 'ぁぃ', language: 'ja', transform: { case: 'none' as const, fullWidth: false, fullSizeKana: true }, expected: 'あい' },
        ] as const;
        cases.forEach(({ text, language, transform, expected }) => {
            const transformed = TextTransform.of(text, [{ span: Span.of(text), style: { transform, language: Option.some(language) } }]);
            assert.strictEqual(transformed.text, expected);
            assert.strictEqual(transformed.offset(0), 0);
            assert.strictEqual(transformed.offset(text.length), expected.length);
        });

        const expanded = TextTransform.of('straße!', [{ span: Span.of('straße!'), style: { transform: { case: 'uppercase', fullWidth: false, fullSizeKana: false }, language: Option.some('de') } }]);
        assert.strictEqual(expanded.text, 'STRASSE!');
        assert.strictEqual(expanded.offset(5), 6);
        assert.strictEqual(expanded.offset(6), 7);
        assert.isTrue(Result.isFailure(Schema.decodeUnknownResult(CharacterStyle)({ transform: { case: 'math-auto', fullWidth: true, fullSizeKana: false } })));
    });
});
