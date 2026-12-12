import { assert, it, onTestFinished, vi } from '@effect/vitest';
import { Format } from '@rasm/format/format';
import { BigDecimal, ByteSize, DateTime, Duration, Option } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const english = new Format({ locales: 'en', numberFormat: { maximumSignificantDigits: 3, roundingPriority: 'auto' } });
const files = { one: 'file', other: 'files' };

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { format: english, size: '0 B', shown: '0B' },
    { format: english, size: '999500 B', shown: '1MB' },
    { format: english, size: '1500 PB', shown: '1,500PB' },
    { format: new Format({ locales: 'en', numberFormat: { maximumSignificantDigits: 2, roundingPriority: 'auto' } }), size: '1050 B', shown: '1.1kB' },
])('formats $size as $shown in the largest decimal unit reached (clamping at PB)', ({ format, size, shown }) => {
    assert.strictEqual(format.bytes(ByteSize.fromStringUnsafe(size)), shown);
});

it.each([
    { format: english, count: 1, noun: files, shown: '1 file' },
    { format: english, count: 1200, noun: files, shown: '1,200 files' },
    { format: english, count: 1, noun: { other: 'selected' }, shown: '1 selected' },
    { format: new Format({ locales: 'pl' }), count: 5, noun: { one: 'plik', few: 'pliki', many: 'plików', other: 'pliku' }, shown: '5 plików' },
])('formats count $count with CLDR plural category as $shown', ({ format, count, noun, shown }) => {
    assert.strictEqual(format.count(count, noun), shown);
});

it.each([
    { format: english, value: 7, total: 12, shown: '07' },
    { format: english, value: 7, total: 9, shown: '7' },
    { format: english, value: 1200, total: 1500, shown: '1200' },
])('pads $value to digit count of $total as $shown in locale digits', ({ format, value, total, shown }) => {
    assert.strictEqual(format.numeral(value, total), shown);
});

it.each([
    { amount: -0, options: undefined, expected: '0' },
    { amount: BigDecimal.make(900_719_925_474_099_312_345n, 2), options: { maximumFractionDigits: 2, maximumSignificantDigits: undefined, roundingPriority: undefined }, expected: '9,007,199,254,740,993,123.45' },
])('formats number $amount as $expected', ({ amount, options, expected }) => {
    assert.strictEqual(new Format({ locales: 'en' }).number(amount, options), expected);
});

it('uses configured list type unless overridden by the caller', () => {
    const formatter = new Format({ locales: 'en', listFormat: { type: 'disjunction' } });
    const items = ['a', 'b', 'c'];
    assert.strictEqual(formatter.list(items), 'a, b, or c');
    assert.strictEqual(formatter.list(items, 'conjunction'), 'a, b, and c');
});

it.each([
    { name: 'zero duration', elapsed: Duration.zero, expected: '0 sec' },
    { name: 'sub-millisecond duration', elapsed: Duration.nanos(500_250n), expected: '500 μs, 250 ns' },
    { name: 'sub-second duration', elapsed: Duration.millis(42), expected: '42 ms' },
    { name: 'sub-minute duration', elapsed: Duration.millis(12_340), expected: '12.3 sec' },
    { name: 'multi-minute duration', elapsed: Duration.sum(Duration.minutes(2), Duration.seconds(5)), expected: '2 min, 5 sec' },
    { name: 'infinite duration', elapsed: Duration.infinity, expected: '∞' },
    { name: 'non-blank Temporal.Duration', elapsed: Temporal.Duration.from({ hours: 1, minutes: 30 }), expected: '1 hr, 30 min' },
    { name: 'blank Temporal.Duration', elapsed: Temporal.Duration.from({ seconds: 0 }), expected: '0 sec' },
])('formats $name as $expected', ({ elapsed, expected }) => {
    assert.strictEqual(new Format({ locales: 'en' }).duration(elapsed), expected);
});

it.each([
    { offset: Duration.millis(59_600), expected: 'in 1 minute' },
    { offset: Duration.millis(-59_600), expected: '1 minute ago' },
    { offset: Duration.sum(Duration.minutes(59), Duration.seconds(31)), expected: 'in 1 hour' },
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
    assert.isTrue(Option.isNone(formatter.displayName('XX', 'region')));
});

it('reuses cached Intl formatter instances across repeated equivalent calls', async () => {
    vi.resetModules();
    onTestFinished(() => {
        vi.resetModules();
    });
    using spy = vi.spyOn(Intl, 'NumberFormat');
    const { Format: FreshFormat } = await import('@rasm/format/format');
    const first = new FreshFormat({ locales: new Intl.Locale('en-US') });
    const second = new FreshFormat({ locales: new Intl.Locale('en-US') });
    assert.strictEqual(first.number(12.34), '12.34');
    assert.strictEqual(second.number(56.78), '56.78');
    assert.strictEqual(new FreshFormat({ locales: new Intl.Locale('ar-EG') }).number(123), '١٢٣');
    assert.strictEqual(spy.mock.calls.length, 2);
});
