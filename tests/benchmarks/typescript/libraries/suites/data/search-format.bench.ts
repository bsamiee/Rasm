import { Digits } from '@rasm/format/digits';
import { Format } from '@rasm/format/format';
import { Query } from '@rasm/search/query';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Prng } from '@rasm/testing/bench/prng';
import { Array, ByteSize, DateTime, Duration, Equivalence, Option, Record, Schema } from 'effect';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CAD_TERMS = ['Window Opening', 'Slab Reinforcement', 'Roof Truss', 'Lighting Schedule', 'Steel Column', 'Glass Mullion', 'Curtain Wall', 'Thermal Bridge'];
const FEATURED = [
    { id: 'wall-a', names: ['Curtain Wall CW-8427', 'Envelope Wall CW-8427'] },
    { id: 'wall-b', names: ['Curtain Wall CW-8427B', 'Envelope Wall CW-8427B'] },
    { id: 'wall-c', names: ['Curtain Wall CW-8427C', 'Envelope Wall CW-8427C'] },
    { id: 'thermal', names: ['Café Thermal TH-1973'] },
    { id: 'file', names: ['ﬁle Elevation EL-3917'] },
    { id: 'arabic', names: ['كِتَابٌ صفحه ۴۲'] },
];
const LOOKUPS = [
    {
        text: 'curtan wall CW-8427',
        expected: ['wall-a', 'wall-b', 'wall-c'],
        ranges: [
            [0, 6],
            [8, 12],
            [13, 15],
            [16, 20],
        ],
    },
    {
        text: 'curtian wall CW-8427',
        expected: ['wall-a', 'wall-b', 'wall-c'],
        ranges: [
            [0, 7],
            [8, 12],
            [13, 15],
            [16, 20],
        ],
    },
    {
        text: 'cafe themral TH-1973',
        expected: ['thermal'],
        ranges: [
            [0, 4],
            [5, 12],
            [13, 15],
            [16, 20],
        ],
    },
    {
        text: 'file elevation EL-3917',
        expected: ['file'],
        ranges: [
            [0, 3],
            [4, 13],
            [14, 16],
            [17, 21],
        ],
    },
    {
        text: 'كتاب صفحه ٤٢',
        expected: ['arabic'],
        ranges: [
            [0, 7],
            [8, 12],
            [13, 15],
        ],
    },
];
const NUMBER_OPTIONS: Intl.NumberFormatOptions = { maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision', signDisplay: 'negative' };
const DATE_OPTIONS: Intl.DateTimeFormatOptions = { timeZone: 'UTC', year: 'numeric', month: 'short', day: 'numeric' };
const BASE_INSTANT = DateTime.makeUnsafe('2026-06-15T12:00:00Z');
const MIXED_EXAMPLES = {
    'en-US': ['2.5MB', '2.5 sec', '0 sheets', 'Jun 15 – 16, 2026'],
    'ar-EG': ['٢٫٥ م.ب', '٢٫٥ ث', '٠ sheets', '١٥–١٦ يونيو ٢٠٢٦'],
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildCorpus = (count: number) => [
    ...FEATURED,
    ...Array.makeBy(count - FEATURED.length, (index) => ({
        id: `document-${index}`,
        names: [`${Array.getUnsafe(CAD_TERMS, index % CAD_TERMS.length)} Level-${(index % 60) + 1} ${100_000 + index}`, `SPEC-${index}`],
    })),
];

const indexCorpus = (corpus: ReturnType<typeof buildCorpus>) => Query.default.index(corpus, ({ names }) => names);

const Search = {
    rank: (index: ReturnType<typeof indexCorpus>) => LOOKUPS.map(({ text }) => index.rank(text).map(({ id }) => id)),
    highlight: (index: ReturnType<typeof indexCorpus>) => LOOKUPS.map(({ text }) => index.matches(text).map(({ item, name, ranges }) => ({ id: item.id, name, ranges }))),
};

const sameRows = Equivalence.Array(Equivalence.Array(Equivalence.String));

const validRanks = (ranks: ReturnType<typeof Search.rank>) =>
    sameRows(
        ranks,
        LOOKUPS.map(({ expected }) => expected),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/search and @rasm/format CAD/BIM lookup and presentation workloads', () => {
    it('Unicode-folded typo-tolerant search across 10k and 100k identifiers', { timeout: 900_000 }, async ({ bench }) => {
        const cases = [10_000, 100_000].map((count) => {
            const corpus = buildCorpus(count);
            return { count, corpus, index: indexCorpus(corpus) };
        });
        const displayNames = new Map(FEATURED.map(({ id, names }) => [id, Array.getUnsafe(names, 0)]));
        const expectedHits = LOOKUPS.map(({ expected, ranges }) => expected.map((id) => ({ id, name: Option.getOrThrow(Option.fromUndefinedOr(displayNames.get(id))), ranges })));
        const registrations = cases.map(({ count, corpus, index }) => [
            BenchmarkCase.sync(bench, `search.index+rank ${count} identifiers`, { work: () => Search.rank(indexCorpus(corpus)), validate: validRanks, fingerprint: (ranks) => ranks }),
            BenchmarkCase.sync(bench, `search.rank warm ${count} identifiers`, { work: () => Search.rank(index), validate: validRanks, fingerprint: (ranks) => ranks }),
            BenchmarkCase.sync(bench, `search.highlight warm ${count} identifiers`, {
                work: () => Search.highlight(index),
                validate: (hits) => Equivalence.Array(Equivalence.Array(Equivalence.Struct({ id: Equivalence.String, name: Equivalence.String, ranges: Equivalence.Array(Equivalence.Array(Equivalence.Number)) })))(hits, expectedHits),
                fingerprint: (hits) => hits,
            }),
        ]);
        const results = await bench.compare(...registrations.flat());
        Array.zip(Array.getUnsafe(registrations, 0), Array.getUnsafe(registrations, registrations.length - 1)).forEach((pair) => Oracle.scale(results, pair));
    });

    it('locale formatting, zero padding, and RTL digit rewriting across 50k values', { timeout: 900_000 }, async ({ bench }) => {
        const rng = Prng.lcg(303);
        const values = Array.makeBy(50_000, () => (rng.nextInt(-20_000_000, 20_000_000) + 0.375) / 100);
        const cases = Record.keys(MIXED_EXAMPLES).map((locales) => {
            const formatter = new Format({ locales });
            const native = new Intl.NumberFormat(locales, NUMBER_OPTIONS);
            const digits = Schema.decodeSync(Digits.System)(native.resolvedOptions().numberingSystem);
            return [1000, values.length].map((count) => {
                const batch = values.slice(0, count);
                const padded = new Intl.NumberFormat(locales, { useGrouping: false, minimumIntegerDigits: String(count).length });
                const plain = new Intl.NumberFormat(locales, { useGrouping: false });
                const expected = batch.map((value, index) => [native.format(value), padded.format(index), plain.format(index)]);
                return { locales, count, formatter, digits, batch, expected };
            });
        });
        const registrations = cases.map((localeCases) =>
            localeCases.map(({ locales, count, formatter, digits, batch, expected }) =>
                BenchmarkCase.sync(bench, `format.number+numeral ${locales} ${count} values`, {
                    work: () => batch.map((value, index) => [formatter.number(value), formatter.numeral(index, batch.length), digits.format(String(index))]),
                    validate: (actual) => sameRows(actual, expected),
                    fingerprint: (actual) => actual,
                }),
            ),
        );
        const results = await bench.compare(...registrations.flat());
        registrations.forEach((series) => Oracle.scale(results, series));
    });

    it('mixed architectural schedule quantities, sizes, durations, and dates', async ({ bench }) => {
        const samples = Array.makeBy(2000, (index) => 2500 + index * 13.75);
        const cases = Record.keys(MIXED_EXAMPLES).map((locales) => {
            const formatter = new Format({ locales, dateTimeFormat: DATE_OPTIONS });
            const bytes = new Intl.NumberFormat(locales, { ...NUMBER_OPTIONS, style: 'unit', unit: 'megabyte', unitDisplay: 'narrow' });
            const duration = new Intl.DurationFormat(locales, { milliseconds: 'numeric', fractionalDigits: 1 });
            const integer = new Intl.NumberFormat(locales, NUMBER_OPTIONS);
            const plural = new Intl.PluralRules(locales, NUMBER_OPTIONS);
            const dates = new Intl.DateTimeFormat(locales, DATE_OPTIONS);
            const start = DateTime.toEpochMillis(BASE_INSTANT);
            const expected = samples.map((value, index) => {
                const count = index % 12;
                return [
                    bytes.format(Math.round(value * 1000) / 1_000_000),
                    duration.format({ seconds: Math.floor(value / 1000), milliseconds: Math.floor(value % 1000), microseconds: Math.floor(value * 1000) % 1000 }),
                    `${integer.format(count)} ${plural.select(count) === 'one' ? 'sheet' : 'sheets'}`,
                    dates.formatRange(start, start + ((index % 14) + 1) * 86_400_000),
                ];
            });
            Oracle.verify(`format.mixed.${locales} reference`, Equivalence.Array(Equivalence.String)(Array.getUnsafe(expected, 0), MIXED_EXAMPLES[locales]));
            return [100, samples.length].map((count) => ({ locales, formatter, values: samples.slice(0, count), count, reference: expected.slice(0, count) }));
        });
        const registrations = cases.map((localeCases) =>
            localeCases.map(({ locales, formatter, values, count, reference }) =>
                BenchmarkCase.sync(bench, `format.mixed ${locales} ${count} values`, {
                    work: () =>
                        values.map((value, index) => [
                            formatter.bytes(ByteSize.bytes(BigInt(Math.round(Math.abs(value) * 1000)))),
                            formatter.duration(Duration.millis(Math.abs(value))),
                            formatter.count(index % 12, { one: 'sheet', other: 'sheets' }),
                            formatter.date(BASE_INSTANT, DateTime.add(BASE_INSTANT, { days: (index % 14) + 1 })),
                        ]),
                    validate: (actual) => sameRows(actual, reference),
                    fingerprint: (actual) => actual,
                }),
            ),
        );
        const results = await bench.compare(...registrations.flat());
        registrations.forEach((series) => Oracle.scale(results, series));
    });
});
