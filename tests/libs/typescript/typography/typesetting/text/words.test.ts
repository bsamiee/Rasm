import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { Span } from '@rasm/typography/text/span';
import { Words } from '@rasm/typography/text/words';
import { Effect, Option } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { text: "can't stop", words: [Words.Word.Letter({ span: Span.make({ start: 0, end: 5 }) }), Words.Word.Letter({ span: Span.make({ start: 6, end: 10 }) })] },
    { text: '🦊3.14 is pi', words: [Words.Word.Number({ span: Span.make({ start: 2, end: 6 }) }), Words.Word.Letter({ span: Span.make({ start: 7, end: 9 }) }), Words.Word.Letter({ span: Span.make({ start: 10, end: 12 }) })] },
    { text: 'a1 2b', words: [Words.Word.Letter({ span: Span.make({ start: 0, end: 2 }) }), Words.Word.Letter({ span: Span.make({ start: 3, end: 5 }) })] },
    { text: 'a_b', words: [Words.Word.Letter({ span: Span.make({ start: 0, end: 3 }) })] },
    { text: 'e\u{301}te\u{301}', words: [Words.Word.Letter({ span: Span.make({ start: 0, end: 5 }) })] },
    { text: '\u{663}\u{664}', words: [Words.Word.Number({ span: Span.make({ start: 0, end: 2 }) })] },
    { text: '  , ;', words: [] },
    { text: '', words: [] },
])('segments $text into letter and number words at word boundaries of WordBreakTest.txt (UAX #29 WB4, WB6, WB7, WB9, WB10, WB11, WB12, WB13a)', ({ text, words }) => {
    assert.deepStrictEqual(Words.of(text, [], Option.none()).words, words);
});

it.effect(
    'segments Thai into dictionary words with the provider loaded for its complex-context characters',
    Effect.fnUntraced(function* () {
        const text = 'ภาษาไทย';
        assert.deepStrictEqual(Words.of(text, [], yield* Words.dictionaries(text)).words, [Words.Word.Letter({ span: Span.make({ start: 0, end: 4 }) }), Words.Word.Letter({ span: Span.make({ start: 4, end: 7 }) })]);
    }),
);

it.effect(
    'loads no dictionary provider for text without complex-context characters',
    Effect.fnUntraced(function* () {
        assertNone(yield* Words.dictionaries('Hello world'));
    }),
);

it('clips the words overlapping a span to that span', () => {
    assert.deepStrictEqual(Words.of('Hello world', [], Option.none()).within(Span.make({ start: 3, end: 8 })), [Words.Word.Letter({ span: Span.make({ start: 3, end: 5 }) }), Words.Word.Letter({ span: Span.make({ start: 6, end: 8 }) })]);
});

it.each([
    { span: Span.make({ start: 0, end: 16 }), numbers: [Span.make({ start: 5, end: 7 }), Span.make({ start: 15, end: 16 })] },
    { span: Span.make({ start: 6, end: 14 }), numbers: [Span.make({ start: 6, end: 7 })] },
    { span: Span.make({ start: 8, end: 14 }), numbers: [] },
])('finds the number words of Room 42, floor 7 inside [$span.start, $span.end)', ({ span, numbers }) => {
    assert.deepStrictEqual(Words.of('Room 42, floor 7', [], Option.none()).numbers(span), numbers);
});

it.each([
    { span: Span.make({ start: 2, end: 2 }), around: Span.make({ start: 0, end: 5 }) },
    { span: Span.make({ start: 3, end: 8 }), around: Span.make({ start: 0, end: 11 }) },
    { span: Span.make({ start: 5, end: 6 }), around: Span.make({ start: 5, end: 6 }) },
])('widens [$span.start, $span.end) of Hello world over every word it touches', ({ span, around }) => {
    assert.deepStrictEqual(Words.of('Hello world', [], Option.none()).around(span), around);
});
