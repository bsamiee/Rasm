import { assert, it } from '@effect/vitest';
import { ChartInspection } from '@rasm/web-charts/inspection';
import { barY } from '@tanstack/charts/bar';
import { lineY } from '@tanstack/charts/line';
import { scaleBand } from '@tanstack/charts/scales/band';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { createChartScene, defineChart } from '@tanstack/charts/scene';
import { Array, Function, MutableRef, Option, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const size = { width: 400, height: 300 };

// --- [FIXTURES] ------------------------------------------------------------------------

const monthly = (window: readonly [number, number]) => {
    const definition = defineChart({ marks: [lineY(Array.range(1, 30), { x: (day) => day, y: (day) => day * 10 })], scales: { x: { scale: scaleLinear, viewport: { domain: window } }, y: { scale: scaleLinear } }, focus: 'nearest-x' });
    return new ChartInspection(createChartScene(definition, size), definition, { extensions: new Set(), positions: Function.constant([]) });
};

const stacked = () => {
    const definition = defineChart({
        marks: [
            barY(
                ['Desktop', 'Mobile', 'Partner'].map((channel) => ({ month: 'Jan', channel, revenue: 100 })),
                { x: 'month', y: 'revenue', color: 'channel' },
            ),
        ],
        scales: { x: { scale: () => scaleBand<string>() }, y: { scale: scaleLinear } },
        focus: 'nearest-x',
    });
    return new ChartInspection(createChartScene(definition, size), definition, { extensions: new Set(), positions: Function.constant([]) });
};

const days = (found: ReturnType<ReturnType<typeof monthly>['locate']>) => Option.map(found, ({ points }) => points.map(({ xValue }) => xValue));

// --- [TESTS] ---------------------------------------------------------------------------

it('reads the segment of a stack the pointer is on, over its whole height', () => {
    const inspection = stacked();
    const { y } = inspection.scene.scales;
    const read = (amount: number) => Option.map(inspection.probe({ x: size.width / 2, y: Number(y?.map(amount)) }), ({ points }) => points.map(({ datum }) => datum.channel));

    assert.deepStrictEqual(
        [5, 95, 105, 195, 205, 295].map(read),
        ['Desktop', 'Desktop', 'Mobile', 'Mobile', 'Partner', 'Partner'].map((channel) => Option.some([channel])),
    );
});

it('hides a kept datum while a zoomed window leaves it out, and finds it again', () => {
    const kept = Option.map(monthly([1, 30]).locate({ value: 3 }), ({ points }) => ({ value: 3, key: String(points[0]?.key) }));
    const through = (window: readonly [number, number]) => Option.flatMap(kept, (target) => days(monthly(window).locate(target)));

    assert.deepStrictEqual([through([11, 16]), through([1, 16])], [Option.none(), Option.some([3])]);
});

it('snaps a value another chart shares to the nearest datum in view alone', () => {
    assert.deepStrictEqual([days(monthly([11, 16]).locate({ value: 12.2 })), days(monthly([11, 16]).locate({ value: 3 }))], [Option.some([12]), Option.none()]);
});

it('walks the readings inside the plot alone, where a line goes on past both ends', () => {
    const definition = defineChart({ marks: [lineY(Array.range(1, 30), { x: (day) => day, y: (day) => day * 10 })], scales: { x: { scale: scaleLinear().domain([10, 20]) }, y: { scale: scaleLinear } }, clip: true, focus: 'nearest-x' });
    const { stops } = new ChartInspection(createChartScene(definition, size), definition, { extensions: new Set(), positions: () => Array.range(1, 30) });

    assert.deepStrictEqual(
        stops.map(({ value }) => value),
        Array.range(10, 20),
    );
});

it('walks a chart of several lines in work that grows with its rows, never with their square', () => {
    const walked = (count: number) => {
        const reads = MutableRef.make(0);
        const rows = Array.range(1, count).flatMap((day) => ['London', 'Tokyo'].map((market, index) => ({ day, market, price: day + index })));
        const definition = defineChart({ marks: [lineY(rows, { x: 'day', y: 'price', z: 'market' })], scales: { x: { scale: scaleLinear }, y: { scale: scaleLinear } }, focus: 'group-x' });
        const scene = createChartScene(definition, size);
        const points = scene.points.map((point) => ({
            ...point,
            get x() {
                MutableRef.increment(reads);
                return point.x;
            },
        }));
        const { stops } = new ChartInspection({ ...scene, points }, definition, { extensions: new Set(), positions: Function.constant([]) });
        assert.deepStrictEqual(
            stops.map(({ value, points: read }) => ({ value, markets: new Set(read.map(({ group }) => group)) })),
            Array.range(1, count).map((value) => ({ value, markets: new Set(['London', 'Tokyo']) })),
        );
        return MutableRef.get(reads);
    };

    assert.isAtMost(walked(400) / walked(100), (4 * Math.log(400)) / Math.log(100));
});

it.prop(
    'answers the nearest position it was given, whether that has a reading or not',
    {
        values: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 100 }))
            .pipe(Schema.NullOr, Schema.Array)
            .check(Schema.isMinLength(2), Schema.isMaxLength(40)),
        share: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
    },
    ({ values, share }) => {
        const rows = [50, ...values].map((level, day) => ({ day, level }));
        const definition = defineChart({ marks: [lineY(rows, { x: 'day', y: 'level' })], scales: { x: { scale: scaleLinear().domain([0, values.length]) }, y: { scale: scaleLinear } }, focus: 'nearest-x' });
        const scene = createChartScene(definition, size);
        const inspection = new ChartInspection(scene, definition, { extensions: new Set(), positions: () => rows.map(({ day }) => day) });
        const { x, y, width } = scene.chart;
        const found = Option.getOrThrow(inspection.probe({ x: x + share * width, y }));

        assert.isAtMost(Math.abs(Number(found.value) - share * values.length), 0.5 + 1e-9);
        assert.deepStrictEqual(
            found.points.map(({ datum }) => datum),
            rows.filter(({ day, level }) => day === found.value && level !== null),
        );
        assert.lengthOf(inspection.stops, rows.length);
    },
);
