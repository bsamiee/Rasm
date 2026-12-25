import { assert, it } from '@effect/vitest';
import { Hierarchy } from '@rasm/web-charts/hierarchy';
import { nestedSunburst } from '@rasm/web-charts/nested-sunburst';
import { Array, Number, Schema } from 'effect';
import { compileScene, overlaps } from '#/fixtures/compile-scene';

// --- [FIXTURES] ------------------------------------------------------------------------

const Slice = Schema.Struct({ letters: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 24 })), value: Schema.Int.check(Schema.isBetween({ minimum: -400, maximum: 400 })) });

const Side = Schema.Int.check(Schema.isBetween({ minimum: 180, maximum: 900 }));

const slices = (rows: readonly (typeof Slice.Type)[], { hole = 0, sweep: [startAngle, endAngle] = [0, 2 * Math.PI] }: { readonly hole?: number; readonly sweep?: readonly [number, number] } = {}) =>
    nestedSunburst(
        Hierarchy.of(
            rows.map(({ letters, value }, index) => ({ name: 'n'.repeat(letters), value, index })),
            { id: ({ index }) => `${index}`, name: ({ row }) => row?.name ?? '', value: 'value' },
        ),
        { innerRadius: ({ radius }) => radius * hole, startAngle, endAngle },
    );

const isWithin = (length: number, position: number) => Number.between(position, { minimum: -1, maximum: length + 1 });

const circleOf = ({ leaves }: ReturnType<typeof compileScene>) => {
    const arcs = leaves.flatMap(({ node, dx, dy }) => (node.kind === 'area' ? node.points.map(([x, y]) => ({ x: x + dx, y: y + dy, radius: Math.hypot(x, y), centerX: dx, centerY: dy })) : []));
    return { arcs, centerX: arcs[0]?.centerX ?? 0, centerY: arcs[0]?.centerY ?? 0, radius: Number.ReducerMax.combineAll(arcs.map(({ radius }) => radius)) };
};

const arcsOf = ({ leaves }: ReturnType<typeof compileScene>) => leaves.flatMap(({ node }) => (node.kind === 'area' ? [node] : []));

const sweepOf = (points: readonly (readonly [number, number])[]) => {
    const angles = points.map(([x, y]) => (Math.atan2(x, -y) + 2 * Math.PI) % (2 * Math.PI));
    return Number.ReducerMax.combineAll(angles) - Number.ReducerMin.combineAll(angles);
};

const colorsOf = (mark: ReturnType<typeof nestedSunburst<{ readonly path: string; readonly people: number }>>) => new Map(compileScene(mark, { width: 400, height: 300 }).scene.points.map(({ datum, color }) => [datum.data.id, color]));

const leadersOf = ({ leaves }: ReturnType<typeof compileScene>) => leaves.flatMap(({ node }) => (node.kind === 'polyline' && node.key.endsWith(':leader') ? [Array.zip(node.points, node.points.slice(1))] : []));

const side = ([ax, ay]: readonly [number, number], [bx, by]: readonly [number, number], [cx, cy]: readonly [number, number]) => Math.sign(Number.round((bx - ax) * (cy - ay) - (by - ay) * (cx - ax), 6));

const meet = ([a, b]: readonly [readonly [number, number], readonly [number, number]], [c, d]: readonly [readonly [number, number], readonly [number, number]]) => side(a, b, c) * side(a, b, d) < 0 && side(c, d, a) * side(c, d, b) < 0;

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('keeps names apart, inside the plot and off the slices of others, whatever their number, length and room', { rows: Schema.Array(Slice).check(Schema.isBetweenLength(1, 16)), width: Side, height: Side, hole: Schema.Literals([0, 0.6]) }, ({ rows, width, height, hole }) => {
    const compiled = compileScene(slices(rows, { hole }), { width, height });
    const { arcs, centerX, centerY, radius } = circleOf(compiled);
    const { names } = compiled;

    names.forEach((name, index) => {
        assert.isTrue([name.left, name.right].every((x) => isWithin(width, x)) && [name.top, name.bottom].every((y) => isWithin(height, y)), `${name.text} leaves the plot`);
        names.slice(index + 1).forEach((other) => assert.isFalse(overlaps(name, other), `${name.text} meets ${other.text}`));
        const nearest = Math.hypot(Number.max(0, Number.max(name.left - centerX, centerX - name.right)), Number.max(0, Number.max(name.top - centerY, centerY - name.bottom)));
        const farthest = Math.hypot(Number.max(Math.abs(name.left - centerX), Math.abs(name.right - centerX)), Number.max(Math.abs(name.top - centerY), Math.abs(name.bottom - centerY)));
        assert.isTrue(farthest <= radius + 0.5 || nearest >= radius - 0.5, `${name.text} lies across the rim`);
    });
    assert.isTrue(arcs.every(({ x, y }) => isWithin(width, x) && isWithin(height, y)));
});

it.prop('leads each name to its slice without crossing the circle or another leader', { rows: Schema.Array(Slice).check(Schema.isBetweenLength(2, 18)), width: Side, height: Side }, ({ rows, width, height }) => {
    const compiled = compileScene(slices(rows, { hole: 0.6 }), { width, height });
    const { centerX, centerY, radius } = circleOf(compiled);
    const leaders = leadersOf(compiled);

    leaders.forEach((leader, index) => {
        leader.forEach(([[x1, y1], [x2, y2]]) => {
            assert.isTrue(isWithin(height, y1) && isWithin(height, y2), 'a leader leaves the plot');
            assert.isAtLeast(Math.hypot((x1 + x2) / 2 - centerX, (y1 + y2) / 2 - centerY), radius - 1, 'a leader crosses the circle');
        });
        leaders.slice(index + 1).forEach((other) =>
            assert.isFalse(
                leader.some((one) => other.some((two) => meet(one, two))),
                'two leaders cross',
            ),
        );
    });
});

it.each([
    { shape: 'a whole circle', sweep: [0, 2 * Math.PI], radius: 100 },
    { shape: 'an upper half', sweep: [-Math.PI / 2, Math.PI / 2], radius: 200 },
    { shape: 'a right half', sweep: [0, Math.PI], radius: 100 },
    { shape: 'a quarter', sweep: [0, Math.PI / 2], radius: 200 },
] as const)('draws $shape as large as a plot of 400 by 200 holds', ({ sweep, radius }) => {
    const { radius: drawn } = circleOf(
        compileScene(
            slices(
                [
                    { letters: 1, value: 1 },
                    { letters: 1, value: 1 },
                ],
                { sweep },
            ),
            { width: 400, height: 200 },
        ),
    );

    assert.approximately(drawn, radius, radius * 0.02);
});

it('tells each slice by name and amount, and leaves a chart without rows empty', () => {
    const { scene } = compileScene(
        slices([
            { letters: 2, value: 3 },
            { letters: 4, value: 5 },
        ]),
        { width: 400, height: 300 },
    );

    assert.deepStrictEqual(
        Array.map(scene.points, ({ xValue, yValue }) => [xValue, yValue]),
        [
            ['nn', 3],
            ['nnnn', 5],
        ],
    );
    assert.lengthOf(compileScene(slices([]), { width: 400, height: 300 }).scene.points, 0);
});

it('takes the gap alike from equal amounts, and at most half of a slice thinner than the gap', () => {
    const compiled = compileScene(slices([1000, 1, 1].map((value) => ({ letters: 1, value }))), { width: 400, height: 300 });
    const [, ...thin] = arcsOf(compiled).map(({ points }) => sweepOf(points.filter(([x, y]) => Math.hypot(x, y) > 100)));

    assert.lengthOf(thin, 2);
    thin.forEach((sweep) => assert.approximately(sweep, Math.PI / 1002, 1e-6));
});

it('draws one amount that is the whole as a full ring without a gap', () => {
    const compiled = compileScene(
        slices(
            [5, -3].map((value) => ({ letters: 1, value })),
            { hole: 0.6 },
        ),
        { width: 400, height: 300 },
    );

    assert.notInclude(arcsOf(compiled)[0]?.path, 'L');
});

it('opens and sorts a team in the color it had among all', () => {
    const whole = Hierarchy.of(
        [
            { path: 'Design/Brand', people: 3 },
            { path: 'Sales/Asia', people: 4 },
            { path: 'Sales/Europe', people: 12 },
        ],
        { path: ({ path }) => path, value: 'people' },
    );
    const colors = colorsOf(nestedSunburst(whole, {}));

    [nestedSunburst(whole.open('/Sales'), {}), nestedSunburst(whole, { sort: (one, other) => other.data.amount - one.data.amount })].forEach((mark) => colorsOf(mark).forEach((color, id) => assert.strictEqual(color, colors.get(id), id)));
    assert.notStrictEqual(colors.get('/Sales'), colors.get('/Design'));
});

it.each([
    { width: 600, labels: ['Chrome 60%', 'Safari 30%', 'Firefox 10%'] },
    { width: 300, labels: ['Chrome', 'Safari', 'Firefox'] },
])('gives up the shares before it cuts a name, $width wide', ({ width, labels }) => {
    const rows = [
        { browser: 'Chrome', visits: 60 },
        { browser: 'Safari', visits: 30 },
        { browser: 'Firefox', visits: 10 },
    ];
    const named = nestedSunburst(Hierarchy.of(rows, { id: ({ browser }) => browser, value: 'visits' }), { detail: ({ amount }) => `${amount}%`, place: 'outside' });

    assert.sameMembers(
        compileScene(named, { width, height: 300 }).names.map(({ text }) => text),
        labels,
    );
});
