import { assert, it } from '@effect/vitest';
import { Format } from '@rasm/format/format';
import { BigDecimal, ByteSize, DateTime, Duration, Option } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const english = new Format({ locales: 'en' });
const files = { one: 'file', other: 'files' };

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { size: '0 B', shown: '0B' },
    { size: '999 B', shown: '999B' },
    { size: '999994 B', shown: '999.99kB' },
    { size: '999995 B', shown: '1MB' },
    { size: '1500 PB', shown: '1,500PB' },
])('shows $size as $shown, in the largest unit its rounded amount reaches', ({ size, shown }) => {
    assert.strictEqual(english.bytes(ByteSize.fromStringUnsafe(size)), shown);
});

it('rounds a size to the configured digits before choosing its unit', () => {
    const coarse = new Format({ locales: 'en', numberFormat: { maximumSignificantDigits: 2, roundingPriority: 'auto' } });
    assert.strictEqual(coarse.bytes(ByteSize.fromStringUnsafe('995 B')), '1kB');
});

it.each([
    { format: english, amount: 1, noun: files, shown: '1 file' },
    { format: english, amount: 1200, noun: files, shown: '1,200 files' },
    { format: english, amount: 1.001, noun: files, shown: '1 file' },
    { format: english, amount: 1, noun: { other: 'selected' }, shown: '1 selected' },
    { format: new Format({ locales: 'pl' }), amount: 3, noun: { one: 'plik', few: 'pliki', many: 'plików', other: 'pliku' }, shown: '3 pliki' },
])('counts $amount as $shown, the noun agreeing with the number shown', ({ format, amount, noun, shown }) => {
    assert.strictEqual(format.count(amount, noun), shown);
});

it.each([
    { locales: 'en', value: 7, total: 9, shown: '7' },
    { locales: 'en', value: 7, total: 10, shown: '07' },
    { locales: 'en', value: 1200, total: 1500, shown: '1200' },
    { locales: 'en-u-nu-mathmono', value: 9, total: 10, shown: '𝟶𝟿' },
])('pads $value of $total in $locales to $shown without grouping', ({ locales, value, total, shown }) => {
    assert.strictEqual(new Format({ locales }).numeral(value, total), shown);
});

it.each([
    { amount: -0, options: undefined, shown: '0' },
    { amount: BigDecimal.make(900_719_925_474_099_312_345n, 2), options: { maximumFractionDigits: 2, maximumSignificantDigits: undefined, roundingPriority: undefined }, shown: '9,007,199,254,740,993,123.45' },
])('shows the number $shown with no negative zero and no digit lost', ({ amount, options, shown }) => {
    assert.strictEqual(english.number(amount, options), shown);
});

it('keeps formatters of two locale objects apart', () => {
    const shown = ['en-US', 'ar-EG'].map((tag) => new Format({ locales: new Intl.Locale(tag) }).number(123));
    assert.deepStrictEqual(shown, ['123', '١٢٣']);
});

it.each([
    { type: undefined, shown: 'a, b, or c' },
    { type: 'conjunction' as const, shown: 'a, b, and c' },
])('joins a list as $shown when the call asks for $type over a configured disjunction', ({ type, shown }) => {
    assert.strictEqual(new Format({ locales: 'en', listFormat: { type: 'disjunction' } }).list(['a', 'b', 'c'], type), shown);
});

it.each([
    { elapsed: Duration.zero, shown: '0 sec' },
    { elapsed: Duration.nanos(500_250n), shown: '500 μs, 250 ns' },
    { elapsed: Duration.millis(42), shown: '42 ms' },
    { elapsed: Duration.millis(12_340), shown: '12.3 sec' },
    { elapsed: Duration.seconds(125), shown: '2 min, 5 sec' },
    { elapsed: Duration.seconds(-125), shown: '-2 min, 5 sec' },
    { elapsed: Duration.infinity, shown: '∞' },
    { elapsed: Temporal.Duration.from({ hours: 1, minutes: 30 }), shown: '1 hr, 30 min' },
    { elapsed: Temporal.Duration.from({ seconds: 0 }), shown: '0 sec' },
])('shows the duration $elapsed as $shown', ({ elapsed, shown }) => {
    assert.strictEqual(english.duration(elapsed), shown);
});

it.each([
    { offset: Duration.millis(59_499), shown: 'in 59 seconds' },
    { offset: Duration.millis(59_500), shown: 'in 1 minute' },
    { offset: Duration.millis(-59_500), shown: '1 minute ago' },
    { offset: Duration.seconds(3571), shown: 'in 1 hour' },
    { offset: Duration.infinity, shown: '∞' },
])('shows the offset $offset as $shown, in the unit its rounded count reaches', ({ offset, shown }) => {
    assert.strictEqual(english.relative(offset), shown);
});

it.each([
    { start: DateTime.makeUnsafe('2026-03-10T00:00:00Z'), end: undefined, shown: 'Mar 10, 2026' },
    { start: DateTime.makeUnsafe('2026-03-10T00:00:00Z'), end: DateTime.makeUnsafe('2026-03-15T00:00:00Z'), shown: 'Mar 10 – 15, 2026' },
    { start: Temporal.PlainDate.from('2026-03-10'), end: Temporal.PlainDate.from('2026-03-15'), shown: 'Mar 10 – 15, 2026' },
])('shows the dates from $start to $end as $shown', ({ start, end, shown }) => {
    assert.strictEqual(new Format({ locales: 'en-US', dateTimeFormat: { timeZone: 'UTC', year: 'numeric', month: 'short', day: 'numeric' } }).date(start, end), shown);
});

it.each([
    { code: 'US', type: 'region' as const, name: 'United States' },
    { code: 'EUR', type: 'currency' as const, name: 'Euro' },
])('names the $type $code $name', ({ code, type, name }) => {
    assert.deepStrictEqual(english.displayName(code, type), Option.some(name));
});

it.each([
    { code: '9999', problem: 'malformed' },
    { code: 'XX', problem: 'unassigned' },
])('has no name for the $problem region $code', ({ code }) => {
    assert.deepStrictEqual(english.displayName(code, 'region'), Option.none());
});
