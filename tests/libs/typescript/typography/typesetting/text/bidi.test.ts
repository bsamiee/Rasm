import { assert, it } from '@effect/vitest';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { TextDirection } from '@rasm/typography/text/direction';
import { Span } from '@rasm/typography/text/span';
import { Array, Function, Option, Order, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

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
    assert.strictEqual(TextDirection.ofLevel(firstParagraph.level), 'LTR');
    assert.strictEqual(TextDirection.ofLevel(secondParagraph.level), 'RTL');
});

it.prop(
    'preserves exact UTF-16 length and permutation bijectivity in BidiInfo.visual',
    {
        codes: Schema.Array(
            Schema.Union(
                [
                    { minimum: 0x20, maximum: 0x20 },
                    { minimum: 0x30, maximum: 0x39 },
                    { minimum: 0x61, maximum: 0x7a },
                    { minimum: 0x06_27, maximum: 0x06_4a },
                ].map((range) => Schema.Int.check(Schema.isBetween(range))),
            ),
        ).check(Schema.isBetweenLength(1, 24)),
    },
    ({ codes }) => {
        const text = String.fromCodePoint(...codes);
        const info = BidiInfo.of(text, Option.none());
        const visual = info.visual(Span.of(text));
        assert.strictEqual(info.levels.length, text.length);
        assert.strictEqual(visual.length, text.length);
        assert.deepStrictEqual(Array.sort(visual, Order.Number), Array.makeBy(text.length, Function.identity));
    },
    { arbitrary: { seed: 4301 } },
);
