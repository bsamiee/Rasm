import { assert, it } from '@effect/vitest';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Breaks } from '@rasm/typography/text/breaks';
import { Span } from '@rasm/typography/text/span';
import { Array, Effect, Option, Order, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const { Hyphenation, Mandatory, Opportunity } = Breaks.Break;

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
        assert.deepStrictEqual((yield* Breaks.of(text, ParagraphStyle.make({}), [])).breaks, breaks);
    }),
);

it.effect.prop(
    'ends every text with a mandatory break after ascending offsets past its start (UAX #14 LB2, LB3)',
    { text: Schema.String.check(Schema.isMinLength(1)) },
    Effect.fnUntraced(function* ({ text }) {
        const { breaks } = yield* Breaks.of(text, ParagraphStyle.make({}), []);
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

it.effect.each([
    { dictionaries: undefined, breaks: [Opportunity({ offset: 4 }), Mandatory({ offset: 7 })] },
    { dictionaries: Option.none(), breaks: [Mandatory({ offset: 7 })] },
])(
    'breaks Thai between dictionary words only with a dictionary provider, given $dictionaries',
    Effect.fnUntraced(function* ({ dictionaries, breaks }) {
        assert.deepStrictEqual((yield* Breaks.of('ภาษาไทย', { ...ParagraphStyle.make({}), dictionaries }, [])).breaks, breaks);
    }),
);

it.effect.each([
    { text: 'hyphenation', language: 'en', style: ParagraphStyle.make({ hyphens: 'auto' }), breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 6, explicit: false }), Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en-GB', style: ParagraphStyle.make({ hyphens: 'auto' }), breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 6, explicit: false }), Hyphenation({ offset: 7, explicit: false }), Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en', style: ParagraphStyle.make({ hyphens: 'manual' }), breaks: [Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: undefined, style: ParagraphStyle.make({ hyphens: 'auto' }), breaks: [Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'zz', style: ParagraphStyle.make({ hyphens: 'auto' }), breaks: [Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en', style: ParagraphStyle.make({ hyphens: 'auto', lineBreak: { strictness: 'Normal', words: 'KeepAll' } }), breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 6, explicit: false }), Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en', style: ParagraphStyle.make({ hyphens: 'auto', lineBreak: { strictness: 'Normal', words: 'BreakAll' } }), breaks: [...Array.range(1, 10).map((offset) => Opportunity({ offset })), Mandatory({ offset: 11 })] },
    { text: 'hyphenation', language: 'en', style: ParagraphStyle.make({ hyphens: 'auto', lineBreak: { strictness: 'Anywhere', words: 'Normal' } }), breaks: [...Array.range(1, 10).map((offset) => Opportunity({ offset })), Mandatory({ offset: 11 })] },
    { text: 'hyphen\u{AD}ation', language: 'en', style: ParagraphStyle.make({ hyphens: 'none' }), breaks: [Mandatory({ offset: 12 })] },
    { text: 'hyphen\u{AD}ation', language: 'en', style: ParagraphStyle.make({ hyphens: 'manual' }), breaks: [Hyphenation({ offset: 7, explicit: true }), Mandatory({ offset: 12 })] },
    { text: 'hyphen\u{AD}ation', language: 'en', style: ParagraphStyle.make({ hyphens: 'auto' }), breaks: [Hyphenation({ offset: 7, explicit: true }), Mandatory({ offset: 12 })] },
    { text: 'hyphen\u{AD}ation', language: 'en', style: ParagraphStyle.make({ hyphens: 'manual', lineBreak: { strictness: 'Anywhere', words: 'Normal' } }), breaks: [...Array.range(1, 11).map((offset) => Opportunity({ offset })), Mandatory({ offset: 12 })] },
    { text: 'représentation', language: 'fr', style: ParagraphStyle.make({ hyphens: 'auto' }), breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 5, explicit: false }), Hyphenation({ offset: 8, explicit: false }), Hyphenation({ offset: 10, explicit: false }), Mandatory({ offset: 14 })] },
    {
        text: 'repre\u{301}sentation',
        language: 'fr',
        style: ParagraphStyle.make({ hyphens: 'auto' }),
        breaks: [Hyphenation({ offset: 2, explicit: false }), Hyphenation({ offset: 6, explicit: false }), Hyphenation({ offset: 9, explicit: false }), Hyphenation({ offset: 11, explicit: false }), Mandatory({ offset: 15 })],
    },
])(
    'hyphenates $text in language $language under hyphens $style.hyphens, line-break $style.lineBreak.strictness, and word-break $style.lineBreak.words (CSS Text hyphens, TeX hyphenation patterns)',
    Effect.fnUntraced(function* ({ text, language, style, breaks }) {
        assert.deepStrictEqual((yield* Breaks.of(text, style, [{ span: Span.of(text), language: Option.fromUndefinedOr(language) }])).breaks, breaks);
    }),
);

it.effect.each([
    { span: Span.make({ start: 0, end: 3 }), breaks: [Opportunity({ offset: 3 })] },
    { span: Span.make({ start: 3, end: 6 }), breaks: [Opportunity({ offset: 6 })] },
    { span: Span.make({ start: 3, end: 3 }), breaks: [] },
    { span: Span.make({ start: 6, end: 8 }), breaks: [Mandatory({ offset: 8 })] },
])(
    'keeps the breaks of ab cd ef after the start of [$span.start, $span.end) up to its end',
    Effect.fnUntraced(function* ({ span, breaks }) {
        assert.deepStrictEqual((yield* Breaks.of('ab cd ef', ParagraphStyle.make({}), [])).within(span), breaks);
    }),
);
