import { assert, it } from '@effect/vitest';
import { Format } from '@rasm/intl/format';
import { BigDecimal, ByteSize, DateTime, Duration, Option, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const COUNTS = new Map<unknown, number>([
    ['second', 60],
    ['minute', 60],
    ['hour', 24],
    ['day', 7],
    ['week', 5],
    ['month', 12],
    ['year', Infinity],
]);

const KINDS = { decimal: {}, percent: { style: 'percent' }, money: { style: 'currency', currency: 'USD' }, compact: { notation: 'compact' } } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const attempt = Option.liftThrowable((show: () => string) => show());

// --- [FIXTURES] ------------------------------------------------------------------------

const english = new Format({ locales: 'en' });
const files = { one: 'file', other: 'files' };

// --- [TESTS] ---------------------------------------------------------------------------

// --- [NUMBERS]

it.each([
    { size: '0 B', formatted: '0B' },
    { size: '999 B', formatted: '999B' },
    { size: '999994 B', formatted: '999.99kB' },
    { size: '999995 B', formatted: '1MB' },
    { size: '1500 PB', formatted: '1,500PB' },
])('shows $size as $formatted, in the largest unit its rounded amount reaches', ({ size, formatted }) => {
    assert.strictEqual(english.bytes(ByteSize.fromStringUnsafe(size)), formatted);
});

it('rounds a size to the configured digits before choosing its unit', () => {
    const coarse = new Format({ locales: 'en', numberFormat: { maximumSignificantDigits: 2, roundingPriority: 'auto' } });
    assert.strictEqual(coarse.bytes(ByteSize.fromStringUnsafe('995 B')), '1kB');
});

it('takes the unit of a size from its bytes beside percentages', () => {
    assert.strictEqual(new Format({ locales: 'en', numberFormat: { style: 'percent' } }).bytes(ByteSize.fromStringUnsafe('20 B')), '20B');
});

it.each([
    { format: english, amount: 1, noun: files, formatted: '1 file' },
    { format: english, amount: 1200, noun: files, formatted: '1,200 files' },
    { format: english, amount: 1.001, noun: files, formatted: '1 file' },
    { format: english, amount: 1, noun: { other: 'selected' }, formatted: '1 selected' },
    { format: new Format({ locales: 'pl' }), amount: 3, noun: { one: 'plik', few: 'pliki', many: 'plików', other: 'pliku' }, formatted: '3 pliki' },
])('counts $amount as $formatted, the noun agreeing with the number shown', ({ format, amount, noun, formatted }) => {
    assert.strictEqual(format.count(amount, noun), formatted);
});

it.each([
    { place: 11, suffix: 'th' },
    { place: 22, suffix: 'nd' },
])('takes $suffix for place $place by ordinal rules', ({ place, suffix }) => {
    assert.strictEqual(english.plural(place, { one: 'st', two: 'nd', few: 'rd', other: 'th' }, 'ordinal'), suffix);
});

it('splits a number into the parts it shows whole', () => {
    const amount = BigDecimal.fromStringUnsafe('-1234.567');
    const options = { style: 'currency', currency: 'EUR' } as const;
    assert.strictEqual(
        english
            .numberParts(amount, options)
            .map(({ value }) => value)
            .join(''),
        english.number(amount, options),
    );
});

it.each([
    { low: 3, high: BigDecimal.fromStringUnsafe('5.001'), options: undefined, formatted: '3–5' },
    { low: 1000, high: 2_500_000, options: { notation: 'compact' as const }, formatted: '1K – 2.5M' },
])('shows the range from $low to $high as $formatted', ({ low, high, options, formatted }) => {
    assert.strictEqual(english.numberRange(low, high, options), formatted);
});

it.each([
    { locales: 'en', value: 7, total: 9, formatted: '7' },
    { locales: 'en', value: 7, total: 10, formatted: '07' },
    { locales: 'en', value: 1234, total: 1500, formatted: '1234' },
    { locales: 'en', value: 7, total: Infinity, formatted: '7' },
    { locales: 'en-u-nu-mathmono', value: 9, total: 10, formatted: '𝟶𝟿' },
])('pads $value of $total in $locales to $formatted without grouping', ({ locales, value, total, formatted }) => {
    assert.strictEqual(new Format({ locales }).paddedNumber(value, total), formatted);
});

it.each([{ style: 'currency' as const, currency: 'EUR' }, { style: 'percent' as const }, { signDisplay: 'always' as const }, { notation: 'compact' as const }, { minimumFractionDigits: 1 }])('pads an ordinal in plain digits beside numbers shown under $0', (numberFormat) => {
    const format = new Format({ locales: 'en', numberFormat });
    assert.deepStrictEqual([format.paddedNumber(7, 10), format.paddedNumber(1.5, 10), format.paddedNumber(1234)], ['07', '01.5', '1234']);
});

it.each([
    { amount: -0, options: undefined, formatted: '0' },
    { amount: BigDecimal.make(900_719_925_474_099_312_345n, 2), options: { maximumFractionDigits: 2, maximumSignificantDigits: undefined, roundingPriority: undefined }, formatted: '9,007,199,254,740,993,123.45' },
])('shows the number $formatted with no negative zero and no digit lost', ({ amount, options, formatted }) => {
    assert.strictEqual(english.number(amount, options), formatted);
});

it.prop(
    'shows the digits a format or a call asks for, as Intl alone does',
    {
        amount: Schema.Finite.check(Schema.isBetween({ minimum: -1e7, maximum: 1e7 })),
        kind: Schema.Literals(Struct.keys(KINDS)),
        digits: Schema.Struct({
            ...Struct.Record(['minimumFractionDigits', 'maximumFractionDigits'], Schema.optionalKey(Schema.Literals([0, 1, 2, 3]))),
            ...Struct.Record(['minimumSignificantDigits', 'maximumSignificantDigits'], Schema.optionalKey(Schema.Literals([1, 2, 3, 4]))),
            roundingIncrement: Schema.optionalKey(Schema.Literals([1, 5, 25])),
            roundingPriority: Schema.optionalKey(Schema.Literals(['auto', 'morePrecision', 'lessPrecision'])),
        }).check(Schema.isMinProperties(1)),
    },
    ({ amount, kind, digits }) => {
        const options = { ...KINDS[kind], ...digits };
        const expected = attempt(() => new Intl.NumberFormat('en', { signDisplay: 'negative', ...options }).format(amount));
        assert.deepStrictEqual([attempt(() => english.number(amount, options)), attempt(() => new Format({ locales: 'en', numberFormat: options }).number(amount))], [expected, expected]);
    },
);

it.each([
    { currency: 'USD', amount: 4.5, formatted: '$4.50' },
    { currency: 'JPY', amount: 1234.5, formatted: '¥1,235' },
    { currency: 'KWD', amount: 1.5, formatted: 'KWD\u00A01.500' },
])('shows $amount $currency in the minor units ISO 4217 gives it, as $formatted', ({ currency, amount, formatted }) => {
    assert.strictEqual(english.number(amount, { style: 'currency', currency }), formatted);
});

it('builds one formatter for each set of options, however many calls ask for it', () => {
    const constructions = vi.spyOn(Intl, 'NumberFormat');
    const format = new Format({ locales: 'en' });
    const formatted = [undefined, { style: 'percent' as const }, undefined, { style: 'percent' as const }].map((options) => format.number(0.5, options));
    assert.deepStrictEqual({ formatted, constructions: constructions.mock.calls.length }, { formatted: ['0.5', '50%', '0.5', '50%'], constructions: 2 });
});

it('keeps formatters of two locale objects apart', () => {
    const formatted = ['en-US', 'ar-EG'].map((tag) => new Format({ locales: new Intl.Locale(tag) }).number(123));
    assert.deepStrictEqual(formatted, ['123', '١٢٣']);
});

// --- [TIMES]

it.each([
    { elapsed: Duration.zero, formatted: '0 sec' },
    { elapsed: Duration.nanos(500_250n), formatted: '500 μs, 250 ns' },
    { elapsed: Duration.millis(42), formatted: '42 ms' },
    { elapsed: Duration.millis(12_340), formatted: '12.3 sec' },
    { elapsed: Duration.seconds(125), formatted: '2 min, 5 sec' },
    { elapsed: Duration.seconds(-125), formatted: '-2 min, 5 sec' },
    { elapsed: Duration.infinity, formatted: '∞' },
    { elapsed: Temporal.Duration.from({ hours: 1, minutes: 30 }), formatted: '1 hr, 30 min' },
    { elapsed: Temporal.Duration.from({ seconds: 0 }), formatted: '0 sec' },
])('shows the duration $elapsed as $formatted', ({ elapsed, formatted }) => {
    assert.strictEqual(english.duration(elapsed), formatted);
});

it.each([
    { offset: Duration.millis(59_499), formatted: 'in 59 seconds' },
    { offset: Duration.millis(59_500), formatted: 'in 1 minute' },
    { offset: Duration.millis(-59_500), formatted: '1 minute ago' },
    { offset: Duration.seconds(3571), formatted: 'in 1 hour' },
    { offset: Duration.days(364), formatted: 'in 1 year' },
    { offset: Duration.infinity, formatted: '∞' },
])('shows the offset $offset as $formatted, in the unit its rounded count reaches', ({ offset, formatted }) => {
    assert.strictEqual(english.relativeTime(offset), formatted);
});

it.prop('counts an offset just short of a larger unit in numbers below it', { unit: Schema.Literals(['1 minute', '1 hour', '1 day', '1 week', '730 hours', '365 days']), share: Schema.Finite.check(Schema.isBetween({ minimum: 0.97, maximum: 1 })) }, ({ unit, share }) => {
    const formatted = /^in (?<count>\d+) (?<unit>[a-z]+?)s?$/v.exec(english.relativeTime(Duration.times(Duration.fromInputUnsafe(unit), share)))?.groups;
    assert.isBelow(Number(formatted?.['count']), COUNTS.get(formatted?.['unit']) ?? 0);
});

it('shows an amount of time in the form one call asks for', () => {
    assert.deepStrictEqual([english.duration(Duration.seconds(125), { style: 'digital' }), english.relativeTime(Duration.days(-1), { numeric: 'auto' })], ['0:02:05', 'yesterday']);
});

it.each([
    { start: DateTime.makeUnsafe('2026-03-10T00:00:00Z'), end: DateTime.makeUnsafe('2026-03-15T00:00:00Z'), formatted: 'Mar 10 – 15, 2026' },
    { start: Temporal.PlainDate.from('2026-03-10'), end: Temporal.PlainDate.from('2026-03-15'), formatted: 'Mar 10 – 15, 2026' },
])('shows the dates from $start to $end as $formatted', ({ start, end, formatted }) => {
    assert.strictEqual(new Format({ locales: 'en-US', dateTimeFormat: { timeZone: 'UTC', year: 'numeric', month: 'short', day: 'numeric' } }).dateRange(start, end), formatted);
});

it.prop('shows any zoned time at the hour of its zone, as Effect does', { instant: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4e12 })), zone: Schema.Literals(['Asia/Tehran', 'America/Chicago', 'Pacific/Kiritimati', '+05:45']) }, ({ instant, zone }) => {
    const zoned = DateTime.makeZonedUnsafe(instant, { timeZone: zone });
    const options = { dateStyle: 'medium', timeStyle: 'long' } as const;
    assert.strictEqual(english.date(zoned, options), DateTime.format(zoned, { locale: 'en', ...options }));
});

it.each([
    { zone: 'its own zone', dateTimeFormat: {}, options: {}, formatted: 'Dec 25, 2026, 02:00', range: '02:00 – 03:00' },
    { zone: 'the zone of the format', dateTimeFormat: { timeZone: 'UTC' }, options: {}, formatted: 'Dec 24, 2026, 22:30', range: '22:30 – 23:30' },
    { zone: 'the zone of the call', dateTimeFormat: { timeZone: 'UTC' }, options: { timeZone: 'America/Chicago' }, formatted: 'Dec 24, 2026, 16:30', range: '16:30 – 17:30' },
])('shows a zoned time in $zone as $formatted', ({ dateTimeFormat, options, formatted, range }) => {
    const format = new Format({ locales: 'en-US', dateTimeFormat: { ...dateTimeFormat, hourCycle: 'h23' } });
    const instant = DateTime.makeZonedUnsafe('2026-12-24T22:30:00Z', { timeZone: 'Asia/Tehran' });
    assert.deepStrictEqual([format.date(instant, { dateStyle: 'medium', timeStyle: 'short', ...options }), format.dateRange(instant, DateTime.add(instant, { hours: 1 }), { timeStyle: 'short', ...options })], [formatted, range]);
});

it('shows a date under the options of one call over those of the format', () => {
    const format = new Format({ locales: 'en-US', dateTimeFormat: { timeZone: 'UTC', dateStyle: 'long' } });
    const start = DateTime.makeUnsafe('2026-03-10T00:00:00Z');
    assert.deepStrictEqual([format.date(start), format.date(start, { dateStyle: 'short' }), format.dateRange(start, DateTime.add(start, { days: 5 }), { dateStyle: 'medium' })], ['March 10, 2026', '3/10/26', 'Mar 10 – 15, 2026']);
});

// --- [WORDS]

it.each([
    { options: undefined, formatted: 'a, b, or c' },
    { options: { type: 'conjunction' as const }, formatted: 'a, b, and c' },
    { options: { style: 'narrow' as const, type: 'unit' as const }, formatted: 'a b c' },
])('joins a list as $formatted when the call asks for $options over a configured disjunction', ({ options, formatted }) => {
    assert.strictEqual(new Format({ locales: 'en', listFormat: { type: 'disjunction' } }).list(['a', 'b', 'c'], options), formatted);
});

it.each([
    { code: 'US', type: 'region' as const, name: Option.some('United States') },
    { code: 'fr', type: 'language' as const, name: Option.some('French') },
    { code: 'EUR', type: 'currency' as const, name: Option.some('Euro') },
    { code: '9999', type: 'region' as const, name: Option.none() },
    { code: 'XX', type: 'region' as const, name: Option.none() },
])('names the $type $code, and none that is malformed or unassigned', ({ code, type, name }) => {
    assert.deepStrictEqual(english.displayName(code, type), name);
});
