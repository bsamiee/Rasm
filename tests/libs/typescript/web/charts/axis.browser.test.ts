import 'virtual:@rasm/web-ui/theme.css';
import { assert, it } from '@effect/vitest';
import { Array, Effect, Number, Schema } from 'effect';
import { AxisCases } from '#/axis.cases';
import { BarCases } from '#/bar.cases';
import { channels } from '#/fixtures/channels.browser';
import { drawChart } from '#/fixtures/drawn-chart.browser';
import { LineCases } from '#/line.cases';

// --- [TYPES] ---------------------------------------------------------------------------

type Corner = readonly [number, number];

// --- [FIXTURES] ------------------------------------------------------------------------

const Name = Schema.Array(Schema.Literals(['Nord', 'Süd', 'Vertrieb', 'Messen', 'und', 'Veranstaltungen', 'Bezirk', 'A', 'Telefonische', 'Bestellungen'])).check(Schema.isMinLength(1), Schema.isMaxLength(5));

const spread = (values: readonly number[]) => ({ low: Number.ReducerMin.combineAll(values), high: Number.ReducerMax.combineAll(values) });

const cornersOf = (line: SVGGraphicsElement): readonly Corner[] => {
    const { x, y: top, width, height: whole } = line.getBBox();
    const y = top + whole / 5;
    const height = (whole * 3) / 5;
    const screen = line.getScreenCTM() ?? new DOMMatrix();
    return [new DOMPoint(x, y), new DOMPoint(x + width, y), new DOMPoint(x + width, y + height), new DOMPoint(x, y + height)].map((corner) => corner.matrixTransform(screen)).map((corner) => [corner.x, corner.y]);
};

const isApart = (one: readonly Corner[], other: readonly Corner[]) =>
    [one, other].some((box) =>
        Array.zip(box, box.slice(1)).some(([[x, y], [nextX, nextY]]) => {
            const length = Math.hypot(nextX - x, nextY - y) || 1;
            const [near, far] = [one, other].map((corners) => spread(corners.map(([left, top]) => (left * (nextY - y) - top * (nextX - x)) / length)));
            return near !== undefined && far !== undefined && (near.high <= far.low + 1 || far.high <= near.low + 1);
        }),
    );

const axesOf = (container: HTMLElement) => {
    const labels = [...container.querySelectorAll('.ts-chart__axes > :is(text, g)')].map((label) => {
        const lines = label instanceof SVGTextElement ? [label] : [...label.querySelectorAll('text')];
        return { text: lines.map(({ textContent }) => textContent).join(' '), boxes: lines.map(cornersOf) };
    });
    const picture = container.querySelector('[part~=Chart-plot]')?.getBoundingClientRect() ?? new DOMRect();
    const grid = [...container.querySelectorAll<SVGGraphicsElement>('.ts-chart__grid line, .ts-chart__axes line')].map((line) => line.getBoundingClientRect());
    const plot = { across: spread(grid.flatMap(({ left, right }) => [left, right])), along: spread(grid.flatMap(({ top, bottom }) => [top, bottom])) };
    return { labels, picture, room: { width: (plot.across.high - plot.across.low) / picture.width, height: (plot.along.high - plot.along.low) / picture.height } };
};

const assertReadable = (container: HTMLElement) => {
    const { labels, picture, room } = axesOf(container);
    const boxes = labels.flatMap(({ text, boxes: own }) => own.map((box) => ({ text, box })));
    const within = { x: Number.between({ minimum: picture.left - 1, maximum: picture.right + 1 }), y: Number.between({ minimum: picture.top - 1, maximum: picture.bottom + 1 }) };

    assert.deepStrictEqual({ cut: boxes.filter(({ box }) => !box.every(([x, y]) => within.x(x) && within.y(y))), covered: boxes.filter((one) => boxes.some((other) => other !== one && !isApart(one.box, other.box))) }, { cut: [], covered: [] });
    assert.isAtLeast(Math.min(room.width, room.height), 0.5);
};

const shownNames = (container: HTMLElement, names: readonly string[]) => {
    const plain = (text: string) => text.replaceAll(/[\s…]/gv, '');
    const { labels } = axesOf(container);
    return labels.flatMap(({ text }) => names.flatMap((name, index) => (text !== '' && (plain(text) === plain(name) || (text.endsWith('…') && plain(name).startsWith(plain(text)))) ? [index] : [])));
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { rule: 'whole hours across the spring clock change in New York', along: 'x', drawn: drawChart(LineCases.clockChange), labels: ['Mar 8', '6:00 AM', '12:00 PM', '6:00 PM', 'Mar 9'] },
    { rule: 'weeks from Sunday in the United States', along: 'x', drawn: drawChart(LineCases.weeks), labels: ['Mar 1', 'Mar 8', 'Mar 15', 'Mar 22', 'Mar 29'] },
    { rule: 'weeks from Monday in Germany', along: 'x', drawn: drawChart(LineCases.german), labels: ['2. März', '9. März', '16. März', '23. März', '30. März'] },
    { rule: 'months of the Persian calendar, the first by its year', along: 'x', drawn: drawChart(LineCases.persian), labels: ['۱۴۰۵', 'اردیبهشت', 'خرداد', 'تیر', 'مرداد', 'شهریور', 'مهر'] },
    { rule: 'tenths with a German comma', along: 'y', drawn: drawChart(LineCases.german), labels: ['0', '0,1', '0,2', '0,3', '0,4', '0,5'] },
    { rule: 'thousandths where a step is that small', along: 'y', drawn: drawChart(LineCases.fine), labels: ['1,000', '1,000.005', '1,000.01', '1,000.015', '1,000.02'] },
] as const)(
    'steps an axis by $rule',
    Effect.fnUntraced(function* ({ along, drawn, labels }) {
        const { ticks } = yield* drawn;

        assert.deepStrictEqual(
            ticks(along).map(({ text }) => text),
            [...labels],
        );
    }),
);

it.effect.each(
    Array.cartesian([320, 480, 760], [
        { reading: 'English', names: channels.english, state: BarCases.english, dir: 'ltr' },
        { reading: 'German', names: channels.german, state: BarCases.german, dir: 'ltr' },
        { reading: 'Persian, right to left', names: channels.persian, state: BarCases.persian, dir: 'rtl' },
        { reading: 'English above the plot', names: channels.english, state: BarCases.top, dir: 'ltr' },
        { reading: 'English beside the bars', names: channels.english, state: BarCases.sideways, dir: 'ltr' },
    ] as const).map(([width, row]) => ({ width, ...row })),
)(
    'names every bar at $width px, $reading',
    Effect.fnUntraced(function* ({ width, names, state, dir }) {
        const { container } = yield* drawChart(state, { dir }, width);

        assertReadable(container);
        assert.deepStrictEqual(
            Array.dedupe(shownNames(container, names)).toSorted(Number.Order),
            names.map((_name, index) => index),
        );
    }),
);

it.effect(
    'names every second bar in full where cut names would read alike',
    Effect.fnUntraced(function* () {
        const { container } = yield* drawChart(BarCases.alike, {}, 320);
        const { labels } = axesOf(container);

        assertReadable(container);
        assert.deepStrictEqual(
            labels.map(({ text }) => text).filter((text) => channels.alike.includes(text)),
            channels.alike.filter((_name, index) => index % 2 === 0),
        );
    }),
);

it.effect.prop(
    'keeps names apart, in the picture and in even steps, for any names at any width',
    { words: Schema.Array(Name).check(Schema.isMinLength(1), Schema.isMaxLength(40)), width: Schema.Int.check(Schema.isBetween({ minimum: 280, maximum: 780 })), side: Schema.Literals(['bottom', 'top', 'left']) },
    Effect.fnUntraced(function* ({ words, width, side }) {
        const names = words.map((name, index) => `${`${index + 1}`.padStart(2, '0')} ${name.join(' ')}`);
        const drawn = yield* drawChart(BarCases.english, {}, width);
        yield* drawn.act(() => {
            drawn.root.send({ _tag: 'Supplied', data: { rows: names.map((name, index) => ({ name, amount: index + 1 })), names: side } });
            return Promise.resolve();
        });
        const shown = Array.dedupe(shownNames(drawn.container, names)).toSorted(Number.Order);
        const [first = -1, second = names.length] = shown;

        assertReadable(drawn.container);
        assert.strictEqual(first, 0);
        assert.deepStrictEqual(
            shown,
            names.map((_name, index) => index).filter((index) => index % second === 0),
        );
    }),
    { arbitrary: { runs: 12 } },
);

it.effect.each([
    { rule: 'large numbers in words', state: AxisCases.millions, labels: ['10m', '15m', '20m', '25m', '30m', '35m', '40m', '45m', '50m'] },
    { rule: 'a range that widens to its stated ticks', state: AxisCases.statedPast, labels: ['0', '50', '100'] },
    { rule: 'stated ticks within a fixed range alone', state: AxisCases.statedOutside, labels: ['0', '50'] },
    { rule: 'no number where there is no data', state: AxisCases.nothing, labels: [] },
    { rule: 'stated limits where there is no data', state: AxisCases.nothingLimited, labels: ['0', '20', '40', '60', '80', '100'] },
])(
    'reads $rule',
    Effect.fnUntraced(function* ({ state, labels }) {
        const { container } = yield* drawChart(state);
        const bottomUp = Array.sortWith(axesOf(container).labels, ({ boxes }) => -(boxes[0]?.[0]?.[1] ?? 0), Number.Order).map(({ text }) => text.toLowerCase());

        assertReadable(container);
        assert.deepStrictEqual(
            bottomUp.filter((text) => /^\d+m?$/v.test(text)),
            labels,
        );
    }),
);

it.effect(
    'keeps months in order when a series skips one and a band lies beneath',
    Effect.fnUntraced(function* () {
        const { ticks } = yield* drawChart(AxisCases.gaps);

        assert.deepStrictEqual(
            Array.sortWith(ticks('x'), ({ x }) => x, Number.Order).map(({ text }) => text),
            ['Jan', 'Feb', 'Mar'],
        );
    }),
);

it.effect(
    'keeps the first and the last of daily bars whole inside the plot',
    Effect.fnUntraced(function* () {
        const { container, marks } = yield* drawChart(AxisCases.dailyBars);
        const lines = [...container.querySelectorAll<SVGLineElement>('.ts-chart__axes line')].map((line) => line.getBBox());
        const longest = (length: 'width' | 'height') => Array.reduce(lines, new DOMRect(), (long, line) => (line[length] >= long[length] ? line : long));
        const { x, width } = longest('width');
        const { y, height } = longest('height');
        const cut = marks().filter((mark) => mark.x - mark.width / 2 < x - 1 || mark.x + mark.width / 2 > x + width + 1 || mark.top < y - 1 || mark.bottom > y + height + 1);

        assert.strictEqual(marks().length, 5);
        assert.deepStrictEqual(cut, []);
    }),
);

it.effect(
    'says where a target lies that is out of range, without a change of the range',
    Effect.fnUntraced(function* () {
        const { container, valueAt } = yield* drawChart(AxisCases.targets);
        const { low } = spread([...container.querySelectorAll<SVGLineElement>('.ts-chart__grid line')].map(({ y1 }) => y1.baseVal.value));
        const written = [...container.querySelectorAll('.ts-chart__reference text')].map(({ textContent }) => textContent);

        assert.isAtMost(valueAt('y', low), 30);
        assert.deepStrictEqual(written, ['Usual range', 'Forecast', 'Target', '↑ Capacity 4,000', 'Launch']);
    }),
);

it.effect(
    'writes the whole date under a cursor, in the language of the reader',
    Effect.fnUntraced(function* () {
        const { container, middle, point } = yield* drawChart(AxisCases.targets);
        yield* point(middle('2 Mar'), 100);

        assert.deepStrictEqual(Array.dedupe([...container.querySelectorAll('.ts-chart__crosshair text')].map(({ textContent }) => textContent)), ['2 Mar 2026']);
    }),
);

it.effect(
    'keeps its shape while it is hidden',
    Effect.fnUntraced(function* () {
        const { act, container, ticks } = yield* drawChart(BarCases.english);
        const shape = () => {
            const { width, height } = container.querySelector('[part~=Chart-plot]')?.getBoundingClientRect() ?? new DOMRect();
            return width / height;
        };
        const before = { shape: shape(), ticks: ticks('y') };
        yield* act(() => {
            container.style.display = 'none';
            return Promise.resolve();
        });
        yield* act(() => {
            container.style.display = '';
            return Promise.resolve();
        });

        assert.deepStrictEqual({ shape: shape(), ticks: ticks('y') }, before);
    }),
);
