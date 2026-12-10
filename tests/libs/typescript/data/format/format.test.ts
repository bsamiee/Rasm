import { Format } from '@rasm/format/format';
import { assert, it, vi } from '@effect/vitest';
import { BigDecimal, ByteSize, DateTime, Duration, Option } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const english = new Format({ locales: 'en', numberFormat: { maximumSignificantDigits: 3, roundingPriority: 'auto' } });
const files = { one: 'file', other: 'files' };

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { format: english, size: '0 B', shown: '0B' },
    { format: english, size: '999 B', shown: '999B' },
    { format: english, size: '1000 B', shown: '1kB' },
    { format: english, size: '1024 B', shown: '1.02kB' },
    { format: english, size: '999499 B', shown: '999kB' },
    { format: english, size: '999500 B', shown: '1MB' },
    { format: english, size: '1499 TB', shown: '1.5PB' },
    { format: english, size: '1500 PB', shown: '1,500PB' },
    { format: new Format({ locales: 'en', numberFormat: { maximumSignificantDigits: 2, roundingPriority: 'auto' } }), size: '1050 B', shown: '1.1kB' },
])('formats $size as $shown in the largest decimal unit reached (clamping at PB)', ({ format, size, shown }) => {
    assert.strictEqual(format.bytes(ByteSize.fromStringUnsafe(size)), shown);
});

it.each([
    { format: english, count: 1, noun: files, shown: '1 file' },
    { format: english, count: 1200, noun: files, shown: '1,200 files' },
    { format: english, count: 1, noun: { other: 'selected' }, shown: '1 selected' },
    { format: new Format({ locales: 'pl' }), count: 2, noun: { one: 'plik', few: 'pliki', many: 'plików', other: 'pliku' }, shown: '2 pliki' },
    { format: new Format({ locales: 'pl' }), count: 5, noun: { one: 'plik', few: 'pliki', many: 'plików', other: 'pliku' }, shown: '5 plików' },
    { format: new Format({ locales: 'ar-EG' }), count: 2, noun: { zero: 'صفر', one: 'ملف', two: 'ملفان', few: 'ملفات', many: 'ملفاً', other: 'ملف' }, shown: '٢ ملفان' },
])('formats count $count with CLDR plural category as $shown', ({ format, count, noun, shown }) => {
    assert.strictEqual(format.count(count, noun), shown);
});

it.each([
    { format: english, value: 7, total: 12, shown: '07' },
    { format: english, value: 7, total: 9, shown: '7' },
    { format: english, value: 1200, total: 1500, shown: '1200' },
    { format: new Format({ locales: 'ar-EG' }), value: 7, total: 12, shown: '٠٧' },
])('pads $value to digit count of $total as $shown in locale digits', ({ format, value, total, shown }) => {
    assert.strictEqual(format.numeral(value, total), shown);
});

it.each([
    { amount: -0, options: undefined, expected: '0' },
    { amount: Number.NaN, options: undefined, expected: 'NaN' },
    { amount: Number.POSITIVE_INFINITY, options: undefined, expected: '∞' },
    { amount: Number.NEGATIVE_INFINITY, options: undefined, expected: '-∞' },
    { amount: 1_234_567n, options: undefined, expected: '1,234,567' },
    { amount: BigDecimal.make(12_345n, 2), options: { maximumFractionDigits: 2, maximumSignificantDigits: undefined, roundingPriority: undefined }, expected: '123.45' },
])('formats number $amount as $expected', ({ amount, options, expected }) => {
    assert.strictEqual(new Format({ locales: 'en' }).number(amount, options), expected);
});

it.each([
    { items: [], type: undefined, expected: '' },
    { items: ['a'], type: undefined, expected: 'a' },
    { items: ['a', 'b', 'c'], type: 'conjunction' as const, expected: 'a, b, and c' },
    { items: ['a', 'b', 'c'], type: 'disjunction' as const, expected: 'a, b, or c' },
])('formats list $items ($type) as $expected', ({ items, type, expected }) => {
    assert.strictEqual(new Format({ locales: 'en' }).list(items, type), expected);
});

it.each([
    { name: 'zero duration', elapsed: Duration.zero, expected: '0 sec' },
    { name: 'sub-millisecond duration', elapsed: Duration.nanos(500_250n), expected: '500 μs, 250 ns' },
    { name: 'sub-second duration', elapsed: Duration.millis(42), expected: '42 ms' },
    { name: 'sub-minute duration', elapsed: Duration.millis(12_340), expected: '12.3 sec' },
    { name: 'multi-minute duration', elapsed: Duration.sum(Duration.minutes(2), Duration.seconds(5)), expected: '2 min, 5 sec' },
    { name: 'infinite duration', elapsed: Duration.infinity, expected: '∞' },
    { name: 'non-blank Temporal.Duration', elapsed: Temporal.Duration.from({ hours: 1, minutes: 30 }), expected: '1 hr, 30 min' },
    { name: 'calendar Temporal.Duration', elapsed: Temporal.Duration.from({ years: 1, months: 2 }), expected: '1 yr, 2 mths' },
    { name: 'blank Temporal.Duration', elapsed: Temporal.Duration.from({ seconds: 0 }), expected: '0 sec' },
])('formats $name as $expected', ({ elapsed, expected }) => {
    assert.strictEqual(new Format({ locales: 'en' }).duration(elapsed), expected);
});

it.each([
    { offset: Duration.seconds(10), expected: 'in 10 seconds' },
    { offset: Duration.millis(59_600), expected: 'in 1 minute' },
    { offset: Duration.millis(-59_600), expected: '1 minute ago' },
    { offset: Duration.sum(Duration.minutes(59), Duration.seconds(31)), expected: 'in 1 hour' },
    { offset: Duration.days(-3), expected: '3 days ago' },
    { offset: Duration.infinity, expected: '∞' },
])('formats relative offset with double-pass unit promotion as $expected', ({ offset, expected }) => {
    assert.strictEqual(new Format({ locales: 'en' }).relative(offset), expected);
});

it('formats DateTime and Temporal single instants and ranges', () => {
    const formatter = new Format({ locales: 'en-US', dateTimeFormat: { timeZone: 'UTC', year: 'numeric', month: 'short', day: 'numeric' } });
    const start = DateTime.makeUnsafe('2026-03-10T00:00:00Z');
    const end = DateTime.makeUnsafe('2026-03-15T00:00:00Z');
    assert.strictEqual(formatter.date(start), 'Mar 10, 2026');
    assert.strictEqual(formatter.date(start, end), 'Mar 10 – 15, 2026');
    assert.strictEqual(formatter.date(Temporal.PlainDate.from('2026-03-10'), Temporal.PlainDate.from('2026-03-15')), 'Mar 10 – 15, 2026');
});

it('resolves displayName for valid codes and returns None for invalid codes', () => {
    const formatter = new Format({ locales: 'en' });
    assert.strictEqual(Option.getOrUndefined(formatter.displayName('US', 'region')), 'United States');
    assert.strictEqual(Option.getOrUndefined(formatter.displayName('EUR', 'currency')), 'Euro');
    assert.isTrue(Option.isNone(formatter.displayName('9999', 'region')));
    assert.isTrue(Option.isNone(formatter.displayName('', 'language')));
});

it('reuses cached Intl formatter instances across repeated equivalent calls', async () => {
    vi.resetModules();
    using spy = vi.spyOn(Intl, 'NumberFormat');
    const { Format: FreshFormat } = await import('@rasm/format/format');
    const formatter = new FreshFormat({ locales: 'en-US' });
    formatter.number(12.34);
    formatter.number(56.78);
    formatter.number(90.12);
    assert.strictEqual(spy.mock.calls.length, 1);

    const localeFormatter = new FreshFormat({ locales: new Intl.Locale('en-US') });
    localeFormatter.number(1);
    new FreshFormat({ locales: new Intl.Locale('en-US') }).number(2);
    assert.strictEqual(spy.mock.calls.length, 2);
});
