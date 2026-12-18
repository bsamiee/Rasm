import { Workload } from '@rasm/bench/workload';
import { Digits } from '@rasm/format/digits';
import { Format } from '@rasm/format/format';
import { Array, ByteSize, Duration, identity, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/format', () => {
    it('Egyptian Arabic numbers, sizes, durations, and digits', async ({ bench, random }) => {
        const locales = 'ar-EG';
        const formatter = new Format({ locales });
        const digits = Schema.decodeSync(Digits.System)('arab');
        const rounding: Intl.NumberFormatOptions = { maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision' };
        const number = new Intl.NumberFormat(locales, rounding);
        const plain = new Intl.NumberFormat(locales, { useGrouping: false });
        const megabytes = new Intl.NumberFormat(locales, { ...rounding, style: 'unit', unit: 'megabyte', unitDisplay: 'narrow' });
        const seconds = new Intl.DurationFormat(locales, { milliseconds: 'numeric', fractionalDigits: 1 });
        await Workload.measure(
            bench,
            [1000, 10_000].map((count) => {
                const draw = random.fork(`values ${count}`);
                return [count, { amounts: Array.makeBy(count, () => draw.int(-20_000_000, 20_000_000) / 100), bytes: Array.makeBy(count, () => draw.int(1_000_000, 900_000_000)), millis: Array.makeBy(count, () => draw.int(1000, 59_999)) }] as const;
            }),
            (workload) => [
                workload('format.number values', { work: ({ amounts }) => amounts.map((amount) => formatter.number(amount)), verify: (texts, { amounts }) => assert.deepStrictEqual(texts, amounts.map(number.format)), cost: identity }),
                workload('format.numeral values', {
                    work: ({ amounts }) => amounts.map((_, index) => formatter.numeral(index, amounts.length)),
                    verify: (texts, { amounts }) =>
                        assert.deepStrictEqual(
                            texts,
                            amounts.map((_, index) => plain.format(index).padStart(String(amounts.length).length, plain.format(0))),
                        ),
                    cost: identity,
                }),
                workload('format.bytes values', {
                    work: ({ bytes }) => bytes.map((size) => formatter.bytes(ByteSize.bytes(size))),
                    verify: (texts, { bytes }) =>
                        assert.deepStrictEqual(
                            texts,
                            bytes.map((size) => megabytes.format(size / 1_000_000)),
                        ),
                    cost: identity,
                }),
                workload('format.duration values', {
                    work: ({ millis }) => millis.map((elapsed) => formatter.duration(Duration.millis(elapsed))),
                    verify: (texts, { millis }) =>
                        assert.deepStrictEqual(
                            texts,
                            millis.map((elapsed) => seconds.format({ seconds: Math.floor(elapsed / 1000), milliseconds: elapsed % 1000 })),
                        ),
                    cost: identity,
                }),
                workload('digits.format values', { work: ({ bytes }) => bytes.map((size) => digits.format(String(size))), verify: (texts, { bytes }) => assert.deepStrictEqual(texts, bytes.map(plain.format)), cost: identity }),
            ],
        );
    });
});
