import { assert, it } from '@effect/vitest';
import { downsample } from '@rasm/web-charts/downsample';
import { Array, Number, Predicate, Schema, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const Broken = { missing: null, invalid: globalThis.Number.NaN, endless: globalThis.Number.POSITIVE_INFINITY };

const Level = Schema.Union([Schema.Int.check(Schema.isBetween({ minimum: -1000, maximum: 1000 })), Schema.Literals(Struct.keys(Broken))]);

const Readings = Schema.Array(Schema.Struct({ stride: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 9 })), market: Schema.Literals(['Tokyo', 'London']), price: Level, volume: Level })).check(Schema.isMinLength(2), Schema.isMaxLength(400));

const Place = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 2000 }));

const levelOf = (level: typeof Level.Type) => (Predicate.isString(level) ? Broken[level] : level);

const rowsOf = (readings: typeof Readings.Type) => Array.mapAccum(readings, 0, (at, { stride, market, price, volume }) => [at + stride, { at: at + stride, market, price: levelOf(price), volume: levelOf(volume) }])[1];

const extent = (values: readonly (number | null)[]) => {
    const known = values.filter((value) => value !== null && globalThis.Number.isFinite(value)).map(globalThis.Number);
    return { lowest: Number.ReducerMin.combineAll(known), highest: Number.ReducerMax.combineAll(known), gap: known.length < values.length };
};

const drawn = (rows: ReturnType<typeof rowsOf>, columns: number, [from, to]: readonly [number, number]) => ({
    before: Number.ReducerMax.combineAll(rows.map(({ at }) => at).filter((at) => at < from)),
    after: Number.ReducerMin.combineAll(rows.map(({ at }) => at).filter((at) => at > to)),
    columns: Array.makeBy(columns, (column) => {
        const start = from + (column * (to - from)) / columns;
        const end = from + ((column + 1) * (to - from)) / columns;
        const inside = rows.filter(({ at }) => at >= start && (at < end || (column === columns - 1 && at === to)));
        return { first: inside[0]?.at, last: inside.at(-1)?.at, price: extent(inside.map(({ price }) => price)), volume: extent(inside.map(({ volume }) => volume)) };
    }),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'draws each line in every pixel column as all of its rows would, and on past both edges of its window',
    { readings: Readings, columns: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 12 })), window: Schema.NullOr(Schema.Tuple([Place, Place])), newestFirst: Schema.Boolean },
    ({ readings, columns, window, newestFirst }) => {
        const rows = newestFirst ? rowsOf(readings).toReversed() : rowsOf(readings);
        const kept = downsample(rows, { x: 'at', y: ['price', 'volume'], series: ({ market }) => market, columns, ...(window !== null && { window }) });

        Object.entries(Object.groupBy(rows, ({ market }) => market)).forEach(([market, line]) => {
            const shown = kept.filter((row) => row.market === market);
            const places = window ?? line.map(({ at }) => at);
            const seen = [Number.ReducerMin.combineAll(places), Number.ReducerMax.combineAll(places)] as const;
            assert.deepStrictEqual(drawn(shown, columns, seen), drawn(line, columns, seen));
            assert.isAtMost(shown.length, columns * 8 + 2);
        });
    },
);

it.prop('keeps the rows of all lines within one limit, with both ends of each', { readings: Readings, limit: Schema.Int.check(Schema.isBetween({ minimum: 14, maximum: 200 })) }, ({ readings, limit }) => {
    const rows = rowsOf(readings);
    const kept = downsample(rows, { x: 'at', y: 'price', series: 'market', columns: 1000, limit });
    const ends = (some: readonly (typeof rows)[number][]) => Object.values(Object.groupBy(some, ({ market }) => market)).map((line) => [line[0]?.at, line.at(-1)?.at]);

    assert.isAtMost(kept.length, limit);
    assert.deepStrictEqual(ends(kept), ends(rows));
});
