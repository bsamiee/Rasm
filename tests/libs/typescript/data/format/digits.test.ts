import { assert, expect, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { Digits } from '@rasm/format/digits';
import { Effect, Option, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ZEROS = { latn: 0x30, arab: 0x6_60, arabext: 0x6_f0, deva: 0x9_66, beng: 0x9_e6, thai: 0xe_50, mathmono: 0x1_d7_f6 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const System = Schema.Literals(Struct.keys(ZEROS));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSystem = Schema.decodeUnknownSync(Digits.System);
const decodeNumeral = Schema.decodeUnknownSync(Digits.Numeral);

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('rewrites the digits of any decimal system as the code points of another', { from: System, to: System, values: Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 9 }))) }, ({ from, to, values }) => {
    const numeral = (system: typeof System.Type) => String.fromCodePoint(...values.map((value) => ZEROS[system] + value));
    assert.strictEqual(Option.getOrThrow(Digits.of(to)).format(numeral(from)), numeral(to));
    assert.strictEqual(Digits.fold(numeral(from)), values.join(''));
});

it('folds digits of several systems in one text and keeps signs, letters, and Roman numerals', () => {
    assert.strictEqual(Digits.fold('-۴۲.۵% (١٢/३४) IV'), '-42.5% (12/34) IV');
});

it.each(['hanidec', 'roman'])('refuses the numbering system %s, whose digits are not decimal digits', (system) => {
    assertNone(Digits.of(system));

    expect(() => decodeSystem(system)).toThrow(Schema.SchemaError);
});

it('offers the numbering systems of ten decimal digits alone, and decodes each', () => {
    const decimal = Intl.supportedValuesOf('numberingSystem').filter((system) => /^\p{Nd}{10}$/v.test(new Intl.NumberFormat('en', { numberingSystem: system, useGrouping: false }).format(1_234_567_890)));
    assert.deepStrictEqual(Digits.System.from.literals, decimal);
    assert.deepStrictEqual(
        decimal.map((system) => decodeSystem(system).system),
        decimal,
    );
});

it.effect(
    'decodes a numbering system name to its digits and encodes them as the name',
    Effect.fnUntraced(function* () {
        const digits = yield* Schema.decodeEffect(Digits.System)('thai');
        assert.strictEqual(digits.format('1984'), '๑๙๘๔');
        assert.strictEqual(yield* Schema.encodeEffect(Digits.System)(digits), 'thai');
    }),
);

it.each([
    { text: '  -۴۲  ', value: -42 },
    { text: '+١٠٥', value: 105 },
    { text: '٩٠٠٧١٩٩٢٥٤٧٤٠٩٩١', value: Number.MAX_SAFE_INTEGER },
])('reads the numeral $text as $value', ({ text, value }) => {
    assert.strictEqual(decodeNumeral(text), value);
});

it.each(['   ', '+', '1.5', '12a', '٩٠٠٧١٩٩٢٥٤٧٤٠٩٩٢'])('refuses %j, which is no safe integer numeral', (text) => {
    expect(() => decodeNumeral(text)).toThrow(Schema.SchemaError);
});
