import { assert, it } from '@effect/vitest';
import { Format } from '@rasm/format/format';
import { BigDecimal, ByteSize, DateTime, Duration, Option, Schema } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const english = new Format({ locales: 'en' });
const files = { one: 'file', other: 'files' };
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

it('takes the unit of a size from its bytes beside percentages', () => {
    assert.strictEqual(new Format({ locales: 'en', numberFormat: { style: 'percent' } }).bytes(ByteSize.fromStringUnsafe('20 B')), '20B');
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
            .parts(amount, options)
            .map(({ value }) => value)
            .join(''),
        english.number(amount, options),
    );
});

it.each([
    { low: 3, high: BigDecimal.fromStringUnsafe('5.001'), options: undefined, shown: '3–5' },
    { low: 1000, high: 2_500_000, options: { notation: 'compact' as const }, shown: '1K – 2.5M' },
])('shows the range from $low to $high as $shown', ({ low, high, options, shown }) => {
    assert.strictEqual(english.range(low, high, options), shown);
});

it.each([
    { locales: 'en', value: 7, total: 9, shown: '7' },
    { locales: 'en', value: 7, total: 10, shown: '07' },
    { locales: 'en', value: 1234, total: 1500, shown: '1234' },
    { locales: 'en', value: 7, total: Infinity, shown: '7' },
    { locales: 'en-u-nu-mathmono', value: 9, total: 10, shown: '𝟶𝟿' },
])('pads $value of $total in $locales to $shown without grouping', ({ locales, value, total, shown }) => {
    assert.strictEqual(new Format({ locales }).paddedNumber(value, total), shown);
});

it.each([{ style: 'currency' as const, currency: 'EUR' }, { style: 'percent' as const }, { signDisplay: 'always' as const }, { notation: 'compact' as const }, { minimumFractionDigits: 1 }])('pads an ordinal in plain digits beside numbers shown under $0', (numberFormat) => {
    const format = new Format({ locales: 'en', numberFormat });
    assert.deepStrictEqual([format.paddedNumber(7, 10), format.paddedNumber(1.5, 10), format.paddedNumber(1234)], ['07', '01.5', '1234']);
});

it.each([
    { amount: -0, options: undefined, shown: '0' },
    { amount: BigDecimal.make(900_719_925_474_099_312_345n, 2), options: { maximumFractionDigits: 2, maximumSignificantDigits: undefined, roundingPriority: undefined }, shown: '9,007,199,254,740,993,123.45' },
])('shows the number $shown with no negative zero and no digit lost', ({ amount, options, shown }) => {
    assert.strictEqual(english.number(amount, options), shown);
});

it.prop(
    'shows the digits a format or a call asks for, as Intl alone does',
    {
        amount: Schema.Finite.check(Schema.isBetween({ minimum: -1e7, maximum: 1e7 })),
        kind: Schema.Literals(['decimal', 'percent', 'money', 'compact']),
        digits: Schema.Struct({
            minimumFractionDigits: Schema.optionalKey(Schema.Literals([0, 1, 2, 3])),
            maximumFractionDigits: Schema.optionalKey(Schema.Literals([0, 1, 2, 3])),
            minimumSignificantDigits: Schema.optionalKey(Schema.Literals([1, 2, 3, 4])),
            maximumSignificantDigits: Schema.optionalKey(Schema.Literals([1, 2, 3, 4])),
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
    { currency: 'USD', amount: 4.5, shown: '$4.50' },
    { currency: 'JPY', amount: 1234.5, shown: '¥1,235' },
    { currency: 'KWD', amount: 1.5, shown: 'KWD\u00A01.500' },
])('shows $amount $currency in the minor units ISO 4217 gives it, as $shown', ({ currency, amount, shown }) => {
    assert.strictEqual(english.number(amount, { style: 'currency', currency }), shown);
});

it('builds one formatter for each set of options, however many calls ask for it', () => {
    const built = vi.spyOn(Intl, 'NumberFormat');
    const format = new Format({ locales: 'en' });
    const shown = [undefined, { style: 'percent' as const }, undefined, { style: 'percent' as const }].map((options) => format.number(0.5, options));
    assert.deepStrictEqual({ shown, built: built.mock.calls.length }, { shown: ['0.5', '50%', '0.5', '50%'], built: 2 });
});

it('keeps formatters of two locale objects apart', () => {
    const shown = ['en-US', 'ar-EG'].map((tag) => new Format({ locales: new Intl.Locale(tag) }).number(123));
    assert.deepStrictEqual(shown, ['123', '١٢٣']);
});

it.each([
    { options: undefined, shown: 'a, b, or c' },
    { options: { type: 'conjunction' as const }, shown: 'a, b, and c' },
    { options: { style: 'narrow' as const, type: 'unit' as const }, shown: 'a b c' },
])('joins a list as $shown when the call asks for $options over a configured disjunction', ({ options, shown }) => {
    assert.strictEqual(new Format({ locales: 'en', listFormat: { type: 'disjunction' } }).list(['a', 'b', 'c'], options), shown);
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
    { offset: Duration.days(364), shown: 'in 1 year' },
    { offset: Duration.infinity, shown: '∞' },
])('shows the offset $offset as $shown, in the unit its rounded count reaches', ({ offset, shown }) => {
    assert.strictEqual(english.relativeTime(offset), shown);
});

it.each([
    { start: DateTime.makeUnsafe('2026-03-10T00:00:00Z'), end: DateTime.makeUnsafe('2026-03-15T00:00:00Z'), shown: 'Mar 10 – 15, 2026' },
    { start: Temporal.PlainDate.from('2026-03-10'), end: Temporal.PlainDate.from('2026-03-15'), shown: 'Mar 10 – 15, 2026' },
])('shows the dates from $start to $end as $shown', ({ start, end, shown }) => {
    assert.strictEqual(new Format({ locales: 'en-US', dateTimeFormat: { timeZone: 'UTC', year: 'numeric', month: 'short', day: 'numeric' } }).dateRange(start, end), shown);
});

it.prop('counts an offset just short of a larger unit in numbers below it', { unit: Schema.Literals(['1 minute', '1 hour', '1 day', '1 week', '730 hours', '365 days']), share: Schema.Finite.check(Schema.isBetween({ minimum: 0.97, maximum: 1 })) }, ({ unit, share }) => {
    const shown = /^in (?<count>\d+) (?<unit>[a-z]+?)s?$/v.exec(english.relativeTime(Duration.times(Duration.fromInputUnsafe(unit), share)))?.groups;
    assert.isBelow(Number(shown?.['count']), COUNTS.get(shown?.['unit']) ?? 0);
});

it.prop('shows any zoned time at the hour of its zone, as Effect does', { at: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4e12 })), zone: Schema.Literals(['Asia/Tehran', 'America/Chicago', 'Pacific/Kiritimati', '+05:45']) }, ({ at, zone }) => {
    const zoned = DateTime.makeZonedUnsafe(at, { timeZone: zone });
    const options = { dateStyle: 'medium', timeStyle: 'long' } as const;
    assert.strictEqual(english.date(zoned, options), DateTime.format(zoned, { locale: 'en', ...options }));
});

it.each([
    { zone: 'its own zone', dateTimeFormat: {}, options: {}, shown: 'Dec 25, 2026, 02:00', range: '02:00 – 03:00' },
    { zone: 'the zone of the format', dateTimeFormat: { timeZone: 'UTC' }, options: {}, shown: 'Dec 24, 2026, 22:30', range: '22:30 – 23:30' },
    { zone: 'the zone of the call', dateTimeFormat: { timeZone: 'UTC' }, options: { timeZone: 'America/Chicago' }, shown: 'Dec 24, 2026, 16:30', range: '16:30 – 17:30' },
])('shows a zoned time in $zone as $shown', ({ dateTimeFormat, options, shown, range }) => {
    const format = new Format({ locales: 'en-US', dateTimeFormat: { ...dateTimeFormat, hourCycle: 'h23' } });
    const at = DateTime.makeZonedUnsafe('2026-12-24T22:30:00Z', { timeZone: 'Asia/Tehran' });
    assert.deepStrictEqual([format.date(at, { dateStyle: 'medium', timeStyle: 'short', ...options }), format.dateRange(at, DateTime.add(at, { hours: 1 }), { timeStyle: 'short', ...options })], [shown, range]);
});

it('shows an amount of time in the form one call asks for', () => {
    assert.deepStrictEqual([english.duration(Duration.seconds(125), { style: 'digital' }), english.relativeTime(Duration.days(-1), { numeric: 'auto' })], ['0:02:05', 'yesterday']);
});

it('shows a date under the options of one call over those of the format', () => {
    const format = new Format({ locales: 'en-US', dateTimeFormat: { timeZone: 'UTC', dateStyle: 'long' } });
    const start = DateTime.makeUnsafe('2026-03-10T00:00:00Z');
    assert.deepStrictEqual([format.date(start), format.date(start, { dateStyle: 'short' }), format.dateRange(start, DateTime.add(start, { days: 5 }), { dateStyle: 'medium' })], ['March 10, 2026', '3/10/26', 'Mar 10 – 15, 2026']);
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
