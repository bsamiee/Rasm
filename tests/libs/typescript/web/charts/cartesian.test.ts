import { assert, it } from '@effect/vitest';
import { cartesian } from '@rasm/web-charts/cartesian';
import { series } from '@rasm/web-charts/series';
import { areaY } from '@tanstack/charts/area';
import { barX, barY } from '@tanstack/charts/bar';
import { crosshair } from '@tanstack/charts/crosshair';
import { dot } from '@tanstack/charts/dot';
import { group } from '@tanstack/charts/group';
import { lineY } from '@tanstack/charts/line';
import { scaleBand } from '@tanstack/charts/scales/band';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { scalePoint } from '@tanstack/charts/scales/point';
import { scaleUtc } from '@tanstack/charts/scales/time';
import { createChartScene } from '@tanstack/charts/scene';
import type { ChartPositionScaleOptions, ChartScaleInput, SceneNode, StaticChartDefinition } from '@tanstack/charts/types';
import { resolveFocusPresentation } from '@tanstack/charts/universal';
import { Array, DateTime, Match, Number, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const amounts: ChartPositionScaleOptions = { scale: scaleLinear, nice: true, grid: true, axis: { line: false, ticks: { size: 0 } } };
const channels = ['shop', 'phone'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Row = Schema.Struct({ shop: Schema.NullOr(Schema.Int.check(Schema.isBetween({ minimum: -900, maximum: 900 }))), phone: Schema.Int.check(Schema.isBetween({ minimum: -900, maximum: 900 })) });

// --- [FIXTURES] ------------------------------------------------------------------------

const named = (rows: readonly (typeof Row.Type)[]) => rows.map((row, index) => ({ ...row, month: `Month ${index + 1}`, start: DateTime.toDateUtc(DateTime.makeUnsafe({ year: 2026, month: 1, day: 1 + index })) }));

const year = named([12, 48, 31, 20, 55].map((shop, index) => ({ shop, phone: 60 - 11 * index })));
const long = series(year, channels);

const banded = () => scaleBand<string>().padding(0.2);
const chartOf = (marks: StaticChartDefinition['marks'], x: ChartPositionScaleOptions, y: ChartPositionScaleOptions, options: Pick<StaticChartDefinition, 'focus'> = {}): StaticChartDefinition => ({ marks, scales: { x, y }, ...options });
const names = (scale: () => ChartScaleInput<string>): ChartPositionScaleOptions => ({ scale, axis: { ticks: { size: 0 } } });

const compiled = (definition: StaticChartDefinition) => createChartScene(definition, { width: 480, height: 240 });
const leavesOf = (nodes: readonly SceneNode[]): readonly SceneNode[] => nodes.filter((node) => node.kind !== 'group' || node.focus === undefined).flatMap((node) => (node.kind === 'group' ? leavesOf(node.children) : [node]));

const cornersOf = Match.type<SceneNode>().pipe(
    Match.when({ kind: 'rect' }, ({ x, y, width, height }) => [
        [x, y],
        [x + width, y + height],
    ]),
    Match.whenOr({ kind: 'polyline' }, { kind: 'area' }, ({ points }) => points.map(([x, y]) => [x, y])),
    Match.when({ kind: 'dot' }, ({ x, y }) => [[x, y]]),
    Match.when({ kind: 'rule' }, ({ x1, y1, x2, y2 }) => [
        [x1, y1],
        [x2, y2],
    ]),
    Match.orElse(() => []),
);

const countOf = (definition: StaticChartDefinition, keys: RegExp) => leavesOf(compiled(definition).nodes).filter(({ key }) => keys.test(key)).length;
const cursorsOf = (definition: StaticChartDefinition) => compiled(definition).focusGuides?.map(({ markId }) => markId) ?? [];

const shapesOf = (scene: ReturnType<typeof compiled>) =>
    leavesOf(scene.nodes)
        .filter(({ key }) => /^(?:area|bar|dot|line|x-grid|y-grid)/v.test(key))
        .map((node) => ({ key: node.key, corners: cornersOf(node) }));

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    {
        chart: 'a line over names',
        derived: cartesian([lineY(year, { x: 'month', y: 'shop' })]),
        written: chartOf(
            [lineY(year, { x: 'month', y: 'shop' })],
            names(() => scalePoint<string>()),
            amounts,
            { focus: 'nearest-x' },
        ),
    },
    { chart: 'bars side by side', derived: cartesian([barY(long, { x: 'month', y: 'value', color: 'series', layout: group() })]), written: chartOf([barY(long, { x: 'month', y: 'value', color: 'series', layout: group() })], names(banded), amounts, { focus: 'group-x' }) },
    { chart: 'bars that lie on their side', derived: cartesian([barX(year, { x: 'shop', y: 'month' })]), written: chartOf([barX(year, { x: 'shop', y: 'month' })], amounts, names(banded), { focus: 'nearest-y' }) },
    { chart: 'a stack over dates', derived: cartesian([areaY(long, { x: 'start', y: 'value', color: 'series' })]), written: chartOf([areaY(long, { x: 'start', y: 'value', color: 'series' })], { scale: scaleUtc }, amounts, { focus: 'group-x' }) },
    { chart: 'dots over two numbers', derived: cartesian([dot(year, { x: 'phone', y: 'shop' })]), written: chartOf([dot(year, { x: 'phone', y: 'shop' })], amounts, amounts) },
])('draws $chart as the definition written out for it', ({ derived, written }) => {
    const one = compiled(derived);
    const other = compiled(written);

    assert.isNotEmpty(shapesOf(other));
    assert.deepStrictEqual(shapesOf(one), shapesOf(other));
    assert.deepStrictEqual([one.scales['x']?.ticks, one.scales['y']?.ticks, derived.focus], [other.scales['x']?.ticks, other.scales['y']?.ticks, written.focus]);
});

it.prop('draws any rows inside the plot, whatever is missing, negative or alone', { rows: Schema.Array(Row).check(Schema.isMaxLength(24)) }, ({ rows }) => {
    const months = named(rows);
    const both = series(months, channels);
    const definitions = [
        cartesian([lineY(both, { x: 'month', y: 'value', color: 'series', points: true })]),
        cartesian([areaY(both, { x: 'start', y: 'value', color: 'series' })]),
        cartesian([barY(both, { x: 'month', y: 'value', color: 'series', layout: group() })]),
        cartesian([barX(months, { x: 'phone', y: 'month' })]),
        cartesian([dot(months, { x: 'phone', y: 'shop', key: 'month' })]),
    ];
    assert.strictEqual(countOf(cartesian([barX(months, { x: 'phone', y: 'month' })]), /^bar-x/v), rows.length);
    definitions.forEach((definition) => {
        const scene = compiled(definition);
        const { x, y, width, height } = scene.chart;
        const spills = shapesOf(scene).flatMap(({ corners }) => corners.flatMap(([across = Number.Number.NaN, down = Number.Number.NaN]) => [x - across, across - x - width, y - down, down - y - height]));
        assert.isAtMost(Number.ReducerMax.combineAll([0, ...spills]), 0.01);
    });
});

it('takes each stated choice and derives the ones beside it', () => {
    const definition = cartesian([lineY(year, { x: 'month', y: 'shop' })], { focus: 'nearest', scales: { y: { scale: scaleLinear().domain([0, 77]), side: 'right', grid: false, axis: { label: 'Orders' } } } });
    const plain = cartesian([lineY(year, { x: 'month', y: 'shop' })]);
    const { scales, chart, width } = compiled(definition);

    assert.deepStrictEqual([scales['y']?.domain, scales['x']?.domain.length, definition.focus], [[0, 77], 5, 'nearest']);
    assert.isBelow(chart.x, width - chart.x - chart.width);
    assert.deepStrictEqual([countOf(definition, /^y-grid/v), countOf(plain, /^y-grid/v)], [0, compiled(plain).scales['y']?.ticks.length]);
});

it('draws a zero line where values lie on both sides of it, and one cursor alone', () => {
    const profit = named([-30, 20, 45].map((phone) => ({ shop: null, phone })));
    const line = lineY(profit, { x: 'month', y: 'phone' });

    assert.deepStrictEqual([countOf(cartesian([line]), /^zero:/v), countOf(cartesian([lineY(year, { x: 'month', y: 'shop' })]), /^zero:/v)], [1, 0]);
    assert.deepStrictEqual([cursorsOf(cartesian([line])), cursorsOf(cartesian([line, crosshair({ id: 'own' })])), cursorsOf(cartesian([line], { cursor: false }))], [['cursor'], ['own'], []]);
});

it('marks each series at the position it reads', () => {
    const scene = compiled(cartesian([lineY(long, { x: 'month', y: 'value', color: 'series' })]));
    const read = scene.points.filter(({ xValue }) => xValue === 'Month 2');
    const { over } = resolveFocusPresentation(scene, { primary: Array.getUnsafe(read, 0), group: read, source: 'pointer', pinned: false });

    assert.sameDeepMembers(
        leavesOf(over).flatMap(cornersOf),
        read.map(({ x, y }) => [x, y]),
    );
});
