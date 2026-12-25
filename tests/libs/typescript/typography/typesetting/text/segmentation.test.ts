import { assert, it } from '@effect/vitest';
import { Segmentation } from '@rasm/typesetting/text/segmentation';
import { Span } from '@rasm/typesetting/text/span';
import { Array, Effect, Option, Order, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const { Hyphenation, Mandatory, Opportunity } = Segmentation.Break;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { text: 'ab cd', breaks: [Opportunity({ offset: 3 }), Mandatory({ offset: 5 })] },
    { text: 'ab  ', breaks: [Mandatory({ offset: 4 })] },
    { text: 'a\nb', breaks: [Mandatory({ offset: 2 }), Mandatory({ offset: 3 })] },
    { text: 'a\r\nb', breaks: [Mandatory({ offset: 3 }), Mandatory({ offset: 4 })] },
    { text: 'a\u{85}b', breaks: [Mandatory({ offset: 2 }), Mandatory({ offset: 3 })] },
    { text: 'a\u{2028}b', breaks: [Mandatory({ offset: 2 }), Mandatory({ offset: 3 })] },
    { text: '', breaks: [] },
])(
    'breaks $text where UAX #14 allows a break and forces one after a hard line break and at the end (LB3, LB4, LB5, LB7, LB18)',
    Effect.fnUntraced(function* ({ text, breaks }) {
        assert.deepStrictEqual((yield* Segmentation.of(text)).breaks, breaks);
    }),
);

it.effect.prop(
    'ends every text with a mandatory break after ascending offsets past its start (UAX #14 LB2, LB3)',
    { text: Schema.String.check(Schema.isMinLength(1)) },
    Effect.fnUntraced(function* ({ text }) {
        const { breaks } = yield* Segmentation.of(text);
        const offsets = breaks.map(({ offset }) => offset);
        assert.deepStrictEqual(
            { offsets, last: Array.last(breaks) },
            {
                offsets: Array.dedupe(
                    Array.sort(
                        offsets.filter((offset) => offset > 0),
                        Order.Number,
                    ),
                ),
                last: Option.some(Mandatory({ offset: text.length })),
            },
        );
    }),
);

it.effect(
    'breaks Thai between dictionary words',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual((yield* Segmentation.of('ภาษาไทย')).breaks, [Opportunity({ offset: 4 }), Mandatory({ offset: 7 })]);
    }),
);

it.effect.each([
    { text: 'hyphenation', language: 'en', style: { hyphens: 'auto' }, breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 6, explicit: false }), Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en-GB', style: { hyphens: 'auto' }, breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 6, explicit: false }), Hyphenation({ offset: 7, explicit: false }), Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en', style: { hyphens: 'manual' }, breaks: [Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: undefined, style: { hyphens: 'auto' }, breaks: [Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'zz', style: { hyphens: 'auto' }, breaks: [Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en', style: { hyphens: 'auto', lineBreak: { strictness: 'Normal', words: 'KeepAll' } }, breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 6, explicit: false }), Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en', style: { hyphens: 'auto', lineBreak: { strictness: 'Normal', words: 'BreakAll' } }, breaks: [...Array.range(1, 10).map((offset) => Opportunity({ offset })), Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en', style: { hyphens: 'auto', lineBreak: { strictness: 'Anywhere', words: 'Normal' } }, breaks: [...Array.range(1, 10).map((offset) => Opportunity({ offset })), Mandatory({ offset: 11 })] },
    { text: 'hyphen\u{AD}ation', language: 'en', style: { hyphens: 'none' }, breaks: [Mandatory({ offset: 12 })] },
    { text: 'hyphen\u{AD}ation', language: 'en', style: { hyphens: 'manual' }, breaks: [Hyphenation({ offset: 7, explicit: true }), Mandatory({ offset: 12 })] },
    { text: 'hyphen\u{AD}ation', language: 'en', style: { hyphens: 'auto' }, breaks: [Hyphenation({ offset: 7, explicit: true }), Mandatory({ offset: 12 })] },
    { text: 'hyphen\u{AD}ation', language: 'en', style: { hyphens: 'manual', lineBreak: { strictness: 'Anywhere', words: 'Normal' } }, breaks: [...Array.range(1, 11).map((offset) => Opportunity({ offset })), Mandatory({ offset: 12 })] },
    { text: 'représentation', language: 'fr', style: { hyphens: 'auto' }, breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 5, explicit: false }), Hyphenation({ offset: 8, explicit: false }), Hyphenation({ offset: 10, explicit: false }), Mandatory({ offset: 14 })] },
    { text: 'repre\u{301}sentation', language: 'fr', style: { hyphens: 'auto' }, breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 6, explicit: false }), Hyphenation({ offset: 9, explicit: false }), Hyphenation({ offset: 11, explicit: false }), Mandatory({ offset: 15 })] },
] as const)(
    'hyphenates $text in language $language under hyphens $style.hyphens, line-break $style.lineBreak.strictness, and word-break $style.lineBreak.words (CSS Text hyphens, TeX hyphenation patterns)',
    Effect.fnUntraced(function* ({ text, language, style, breaks }) {
        assert.deepStrictEqual((yield* Segmentation.of(text, { style, language: [{ span: Span.of(text), language }] })).breaks, breaks);
    }),
);

it.effect.each([
    { span: Span.between(0, 3), breaks: [Opportunity({ offset: 3 })] },
    { span: Span.between(3, 6), breaks: [Opportunity({ offset: 6 })] },
    { span: Span.between(3, 3), breaks: [] },
    { span: Span.between(6, 8), breaks: [Mandatory({ offset: 8 })] },
])(
    'keeps the breaks of ab cd ef after the start of [$span.start, $span.end) up to its end',
    Effect.fnUntraced(function* ({ span, breaks }) {
        assert.deepStrictEqual((yield* Segmentation.of('ab cd ef')).within(span).breaks, breaks);
    }),
);

it.effect.each([
    {
        text: "can't stop",
        words: [
            { span: Span.between(0, 5), kind: 'letter' },
            { span: Span.between(6, 10), kind: 'letter' },
        ],
    },
    {
        text: '🦊3.14 is pi',
        words: [
            { span: Span.between(2, 6), kind: 'number' },
            { span: Span.between(7, 9), kind: 'letter' },
            { span: Span.between(10, 12), kind: 'letter' },
        ],
    },
    {
        text: 'a1 2b',
        words: [
            { span: Span.between(0, 2), kind: 'letter' },
            { span: Span.between(3, 5), kind: 'letter' },
        ],
    },
    { text: 'a_b', words: [{ span: Span.between(0, 3), kind: 'letter' }] },
    { text: 'e\u{301}te\u{301}', words: [{ span: Span.between(0, 5), kind: 'letter' }] },
    { text: '\u{663}\u{664}', words: [{ span: Span.between(0, 2), kind: 'number' }] },
    { text: '  , ;', words: [] },
    { text: '', words: [] },
] as const)(
    'segments $text into letter and number words at word boundaries of WordBreakTest.txt (UAX #29 WB4, WB6, WB7, WB9, WB10, WB11, WB12, WB13a)',
    Effect.fnUntraced(function* ({ text, words }) {
        assert.deepStrictEqual((yield* Segmentation.of(text)).words, words);
    }),
);

it.effect(
    'segments Thai into dictionary words with the provider loaded for its complex-context characters',
    Effect.fnUntraced(function* () {
        const text = 'ภาษาไทย';
        assert.deepStrictEqual((yield* Segmentation.of(text)).words, [
            { span: Span.between(0, 4), kind: 'letter' },
            { span: Span.between(4, 7), kind: 'letter' },
        ]);
    }),
);

it.effect(
    'clips the words overlapping a span to that span',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual((yield* Segmentation.of('Hello world')).wordsIn(Span.between(3, 8)), [
            { span: Span.between(3, 5), kind: 'letter' },
            { span: Span.between(6, 8), kind: 'letter' },
        ]);
    }),
);

it.effect.each([
    { span: Span.between(0, 16), numbers: [Span.between(5, 7), Span.between(15, 16)] },
    { span: Span.between(6, 14), numbers: [Span.between(6, 7)] },
    { span: Span.between(8, 14), numbers: [] },
])(
    'finds the number words of Room 42, floor 7 inside [$span.start, $span.end)',
    Effect.fnUntraced(function* ({ span, numbers }) {
        assert.deepStrictEqual(
            (yield* Segmentation.of('Room 42, floor 7')).wordsIn(span).flatMap((word) => (word.kind === 'number' ? [word.span] : [])),
            numbers,
        );
    }),
);

it.effect.each([
    { span: Span.between(2, 2), around: Span.between(0, 5) },
    { span: Span.between(3, 8), around: Span.between(0, 11) },
    { span: Span.between(5, 6), around: Span.between(5, 6) },
])(
    'widens [$span.start, $span.end) of Hello world over every word it touches',
    Effect.fnUntraced(function* ({ span, around }) {
        assert.deepStrictEqual((yield* Segmentation.of('Hello world')).around(span), around);
    }),
);

it.effect.each([
    { text: 'Hello', code: 'Latn', spacing: 'other' },
    { text: 'Ελληνικά', code: 'Grek', spacing: 'other' },
    { text: 'שלום', code: 'Hebr', spacing: 'other' },
    { text: 'नमस्ते', code: 'Deva', spacing: 'other' },
    { text: 'مرحبا', code: 'Arab', spacing: 'cursive' },
    { text: 'ܫܠܡܐ', code: 'Syrc', spacing: 'cursive' },
    { text: 'ᠮᠣᠩᠭᠣᠯ', code: 'Mong', spacing: 'cursive' },
    { text: 'ߒߞߏ', code: 'Nkoo', spacing: 'cursive' },
    { text: 'ภาษา', code: 'Thai', spacing: 'clustered' },
    { text: 'ພາສາ', code: 'Laoo', spacing: 'clustered' },
    { text: 'ខ្មែរ', code: 'Khmr', spacing: 'clustered' },
    { text: 'မြန်မာ', code: 'Mymr', spacing: 'clustered' },
    { text: '漢字', code: 'Hani', spacing: 'block' },
    { text: 'ひらがな', code: 'Hira', spacing: 'block' },
    { text: 'カタカナ', code: 'Kana', spacing: 'block' },
    { text: '한글', code: 'Hang', spacing: 'block' },
    { text: 'ㄅㄆ', code: 'Bopo', spacing: 'block' },
    { text: 'ꆈꌠ', code: 'Yiii', spacing: 'block' },
] as const)(
    'places $text in one $code run of the $spacing script category of CSS Text',
    Effect.fnUntraced(function* ({ text, code, spacing }) {
        assert.deepStrictEqual(
            (yield* Segmentation.of(text)).scripts().map((run) => [run.span, run.code, run.spacing]),
            [[Span.of(text), code, spacing]],
        );
    }),
);

it.effect.each([
    {
        text: 'Hello (مرحبا) 東京 ภาษาไทย',
        runs: [
            { code: 'Latn', spacing: 'other', text: 'Hello (' },
            { code: 'Arab', spacing: 'cursive', text: 'مرحبا' },
            { code: 'Latn', spacing: 'other', text: ') ' },
            { code: 'Hani', spacing: 'block', text: '東京 ' },
            { code: 'Thai', spacing: 'clustered', text: 'ภาษาไทย' },
        ],
    },
    {
        text: '(مرحبا) abc',
        runs: [
            { code: 'Arab', spacing: 'cursive', text: '(مرحبا) ' },
            { code: 'Latn', spacing: 'other', text: 'abc' },
        ],
    },
    { text: '123', runs: [{ code: 'Zyyy', spacing: 'other', text: '123' }] },
    { text: 'ラーメン', runs: [{ code: 'Kana', spacing: 'block', text: 'ラーメン' }] },
    { text: 'नमस्ते।', runs: [{ code: 'Deva', spacing: 'other', text: 'नमस्ते।' }] },
    {
        text: '東京です',
        runs: [
            { code: 'Hani', spacing: 'block', text: '東京' },
            { code: 'Hira', spacing: 'block', text: 'です' },
        ],
    },
    {
        text: 'abＡＢcd',
        runs: [
            { code: 'Latn', spacing: 'other', text: 'ab' },
            { code: 'Latn', spacing: 'block', text: 'ＡＢ' },
            { code: 'Latn', spacing: 'other', text: 'cd' },
        ],
    },
])(
    'splits $text into script runs, common characters joining their run and closing brackets their opener (UAX #24)',
    Effect.fnUntraced(function* ({ text, runs }) {
        assert.deepStrictEqual(
            (yield* Segmentation.of(text)).scripts().map(({ code, spacing, span }) => ({ code, spacing, text: span.slice(text) })),
            runs,
        );
    }),
);

it.effect(
    'reports the script runs of a span as offsets into the whole text',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual(
            (yield* Segmentation.of('abc مرحبا')).scripts(Span.between(2, 6)).map(({ code, spacing, span: { start, end } }) => ({ code, spacing, start, end })),
            [
                { code: 'Latn', spacing: 'other', start: 2, end: 4 },
                { code: 'Arab', spacing: 'cursive', start: 4, end: 6 },
            ],
        );
    }),
);
