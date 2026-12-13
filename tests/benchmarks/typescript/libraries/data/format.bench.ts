import { Digits } from '@rasm/format/digits';
import { Format } from '@rasm/format/format';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, ByteSize, DateTime, Duration, Record, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(5000, 50_000);

const NUMBER_OPTIONS: Intl.NumberFormatOptions = { maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision', signDisplay: 'negative' };

const DATE_OPTIONS: Intl.DateTimeFormatOptions = { timeZone: 'UTC', year: 'numeric', month: 'short', day: 'numeric' };

const BASE_INSTANT = DateTime.makeUnsafe('2026-06-15T12:00:00Z');

const SCHEDULE_EXAMPLES = {
    'en-US': ['2.5MB', '2.5 sec', '0 sheets', 'Jun 15 – 16, 2026'],
    'ar-EG': ['٢٫٥ م.ب', '٢٫٥ ث', '٠ sheets', '١٥–١٦ يونيو ٢٠٢٦'],
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/format', () => {
    it('locale numbers, zero-padded numerals, and digit rewriting', { timeout: 900_000 }, async ({ bench, random }) => {
        const source = random.fork('values');
        const values = Array.makeBy(Array.lastNonEmpty(SIZES), () => (source.int(-20_000_000, 20_000_000) + 0.375) / 100);
        const rows = Array.map(SIZES, (count) => {
            const batch = values.slice(0, count);
            return Array.map(Record.keys(SCHEDULE_EXAMPLES), (locales) => {
                const formatter = new Format({ locales });
                const native = new Intl.NumberFormat(locales, NUMBER_OPTIONS);
                const digits = Schema.decodeSync(Digits.System)(native.resolvedOptions().numberingSystem);
                const padded = new Intl.NumberFormat(locales, { useGrouping: false, minimumIntegerDigits: String(count).length });
                const plain = new Intl.NumberFormat(locales, { useGrouping: false });
                const expected = batch.map((value, index) => [native.format(value), padded.format(index), plain.format(index)]);
                return BenchmarkCase.sync(bench, `format.number+numeral+digits ${locales} ${count} values`, {
                    work: () => batch.map((value, index) => [formatter.number(value), formatter.numeral(index, count), digits.format(String(index))]),
                    validate: (actual) => assert.deepStrictEqual(actual, expected),
                });
            });
        });
        await Oracle.scale(bench, rows);
    });

    it('schedule sizes, durations, counts, and date ranges', { timeout: 900_000 }, async ({ bench }) => {
        const samples = Array.makeBy(Array.lastNonEmpty(SIZES), (index) => 2500 + (index % 4000) * 13.75);
        const start = DateTime.toEpochMillis(BASE_INSTANT);
        const locales = Array.map(Record.keys(SCHEDULE_EXAMPLES), (locale) => {
            const bytes = new Intl.NumberFormat(locale, { ...NUMBER_OPTIONS, style: 'unit', unit: 'megabyte', unitDisplay: 'narrow' });
            const duration = new Intl.DurationFormat(locale, { milliseconds: 'numeric', fractionalDigits: 1 });
            const integer = new Intl.NumberFormat(locale, NUMBER_OPTIONS);
            const plural = new Intl.PluralRules(locale, NUMBER_OPTIONS);
            const dates = new Intl.DateTimeFormat(locale, DATE_OPTIONS);
            const expected = samples.map((value, index) => [
                bytes.format(Math.round(value * 1000) / 1_000_000),
                duration.format({ seconds: Math.floor(value / 1000), milliseconds: Math.floor(value % 1000), microseconds: Math.floor(value * 1000) % 1000 }),
                `${integer.format(index % 12)} ${plural.select(index % 12) === 'one' ? 'sheet' : 'sheets'}`,
                dates.formatRange(start, start + ((index % 14) + 1) * 86_400_000),
            ]);
            assert.deepStrictEqual(Array.getUnsafe(expected, 0), SCHEDULE_EXAMPLES[locale]);
            return { locale, formatter: new Format({ locales: locale, dateTimeFormat: DATE_OPTIONS }), expected };
        });
        const rows = Array.map(SIZES, (count) => {
            const values = samples.slice(0, count);
            return Array.map(locales, ({ locale, formatter, expected }) => {
                const reference = expected.slice(0, count);
                return BenchmarkCase.sync(bench, `format.bytes+duration+count+date ${locale} ${count} values`, {
                    work: () =>
                        values.map((value, index) => [
                            formatter.bytes(ByteSize.bytes(BigInt(Math.round(value * 1000)))),
                            formatter.duration(Duration.millis(value)),
                            formatter.count(index % 12, { one: 'sheet', other: 'sheets' }),
                            formatter.date(BASE_INSTANT, DateTime.add(BASE_INSTANT, { days: (index % 14) + 1 })),
                        ]),
                    validate: (actual) => assert.deepStrictEqual(actual, reference),
                });
            });
        });
        await Oracle.scale(bench, rows);
    });
});
