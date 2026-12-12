import { assert, it } from '@effect/vitest';
import { Digits } from '@rasm/format/digits';
import { Effect, Option, Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DecimalSystem = Schema.Literals(['latn', 'arab', 'arabext', 'deva', 'beng', 'thai']);
const DigitString = Schema.String.check(Schema.isPattern(/^[0-9]{1,12}$/u));

// --- [TESTS] ---------------------------------------------------------------------------

it('transliterates every digit of a system in both directions', () => {
    const arab = Option.getOrThrow(Digits.of('arab'));
    assert.strictEqual(arab.format('0123456789'), '٠١٢٣٤٥٦٧٨٩');
    assert.strictEqual(Digits.fold('٠١٢٣٤٥٦٧٨٩'), '0123456789');
});

it('returns None for a numbering system whose digits are not decimal digits', () => {
    assert.isTrue(Option.isNone(Digits.of('hanidec')));
});

it('folds mixed decimal systems but preserves punctuation, letters and non-decimal numerals', () => {
    assert.strictEqual(Digits.fold('-۴۲.۵% (١٢/३४) IV'), '-42.5% (12/34) IV');
});

it('transliterates directly between non-Latin decimal numbering systems', () => {
    const deva = Option.getOrThrow(Digits.of('deva'));
    assert.strictEqual(deva.format('صفحه ۴۲ و ٠٧'), 'صفحه ४२ و ०७');
});

it.prop(
    'decimal system format and fold form a bijection over ASCII digit strings',
    { system: DecimalSystem, digits: DigitString },
    ({ system, digits }) => {
        const script = Option.getOrThrow(Digits.of(system));
        const formatted = script.format(digits);
        assert.strictEqual(Digits.fold(formatted), digits);
        assert.strictEqual(script.format(formatted), formatted);
    },
    { arbitrary: { seed: 42 } },
);

it.effect(
    'decodes and encodes Digits.System for decimal systems and rejects algorithmic ones',
    Effect.fnUntraced(function* () {
        const arab = Option.getOrThrow(Digits.of('arab'));
        assert.deepStrictEqual(yield* Schema.decodeEffect(Digits.System)('arab'), arab);
        assert.strictEqual(yield* Schema.encodeEffect(Digits.System)(arab), 'arab');
        assert.isTrue(Result.isFailure(Schema.decodeResult(Digits.System)('roman')));
    }),
);

it.each([
    { input: '  -۴۲  ', value: -42 },
    { input: '+١٠٥', value: 105 },
])('decodes Digits.Numeral $input as integer $value', ({ input, value }) => {
    assert.strictEqual(Schema.decodeSync(Digits.Numeral)(input), value);
});

it.each(['   ', '1.5', '12a'])('rejects invalid Digits.Numeral %j', (bad) => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(Digits.Numeral)(bad)));
});
