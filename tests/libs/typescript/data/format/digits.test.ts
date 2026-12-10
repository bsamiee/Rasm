import { Digits } from '@rasm/format/digits';
import { assert, it } from '@effect/vitest';
import { Effect, Option, Result, Schema } from 'effect';
import { TestSchema } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DecimalSystem = Schema.Literals(['latn', 'arab', 'arabext', 'deva', 'beng', 'thai']);
const DigitString = Schema.String.check(Schema.isPattern(/^[0-9]{1,12}$/u));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { system: 'latn', digits: '0123456789' },
    { system: 'arab', digits: '٠١٢٣٤٥٦٧٨٩' },
    { system: 'arabext', digits: '۰۱۲۳۴۵۶۷۸۹' },
    { system: 'deva', digits: '०१२३४५६७८९' },
])('resolves decimal numbering system $system with exact Unicode table', ({ system, digits }) => {
    const resolved = Option.getOrThrow(Digits.of(system));
    assert.strictEqual(resolved.system, system);
    assert.strictEqual(resolved.table.join(''), digits);
});

it.each(['roman', 'romanlow', 'hanidec', 'armn', 'unknown', ''])('returns None for non-decimal or unknown system %j', (system) => {
    assert.isTrue(Option.isNone(Digits.of(system)));
});

it.each([
    { input: '٠١٢٣٤٥٦٧٨٩', folded: '0123456789' },
    { input: '۰۱۲۳۴۵۶۷۸۹', folded: '0123456789' },
    { input: '०१२३४५६७८९', folded: '0123456789' },
    { input: '-۴۲.۵% (١٢/३४)', folded: '-42.5% (12/34)' },
    { input: 'plain text IV', folded: 'plain text IV' },
])('folds decimal digits in $input to ASCII $folded while preserving non-Nd characters', ({ input, folded }) => {
    assert.strictEqual(Digits.fold(input), folded);
});

it('transliterates directly between non-Latin decimal numbering systems', () => {
    const deva = Option.getOrThrow(Digits.of('deva'));
    assert.strictEqual(deva.format('صفحه ۴۲ و ٠٧'), 'صفحه ४२ و ०७');
});

it.prop(
    'Digits.fold is idempotent on arbitrary strings',
    { text: Schema.String },
    ({ text }) => {
        assert.strictEqual(Digits.fold(Digits.fold(text)), Digits.fold(text));
    },
    { arbitrary: { seed: 42 } },
);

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
        assert.strictEqual(yield* Schema.decodeEffect(Digits.System)('arab'), arab);
        assert.strictEqual(yield* Schema.encodeEffect(Digits.System)(arab), 'arab');
        assert.isTrue(Result.isFailure(Schema.decodeResult(Digits.System)('roman')));
        assert.isTrue(Result.isFailure(Schema.decodeResult(Digits.System)('nope')));
    }),
);

it.each([
    { input: '42', value: 42 },
    { input: '  -۴۲  ', value: -42 },
    { input: '+١٠٥', value: 105 },
    { input: '०', value: 0 },
])('decodes Digits.Numeral $input as integer $value', ({ input, value }) => {
    assert.strictEqual(Schema.decodeSync(Digits.Numeral)(input), value);
});

it.each(['', '   ', '1.5', '12a', 'IV', '١٢.٣', '1 2'])('rejects invalid Digits.Numeral %j', (bad) => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(Digits.Numeral)(bad)));
});

it.effect(
    'round-trips integers through Digits.Numeral encoding',
    Effect.fnUntraced(function* () {
        const asserts = new TestSchema.Asserts(Digits.Numeral);
        yield* asserts.encoding().succeedEffect(-7, '-7');
        yield* asserts.decoding().succeedEffect('  +٢٥ ', 25);
        assert.strictEqual(yield* Schema.decodeEffect(Digits.Numeral)('  +٢٥ '), 25);
    }),
);
