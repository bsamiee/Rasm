import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { Array, Effect, Match, Number, Schema } from 'effect';
import { userEvent } from 'vitest/browser';
import { drawChart } from '#/fixtures/draw-chart.browser';
import { ScatterCases } from '#/scatter.cases';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const Gestures = Schema.Union([Schema.Struct({ wheel: Schema.Literals([-240, -60, 60, 240]), at: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })) }), Schema.Struct({ key: Schema.Literals(['+', '-', '_', '0', 'ArrowLeft', 'ArrowRight', 'Home', 'End']), shiftKey: Schema.Boolean })])
    .pipe(Schema.Array)
    .check(Schema.isMinLength(3), Schema.isMaxLength(6));

const gesture = ({ act, surface }: Pick<Effect.Success<ReturnType<typeof drawChart>>, 'act' | 'surface'>) =>
    Match.type<(typeof Gestures.Type)[number]>().pipe(
        Match.when({ key: Match.string }, ({ key, shiftKey }) => act(() => Promise.resolve(surface.dispatchEvent(new KeyboardEvent('keydown', { key, shiftKey, bubbles: true, cancelable: true }))))),
        Match.orElse(({ wheel, at }) => {
            const { left, top, width } = surface.getBoundingClientRect();
            return act(() => Promise.resolve(surface.dispatchEvent(new WheelEvent('wheel', { deltaY: wheel, ctrlKey: true, bubbles: true, cancelable: true, clientX: left + at * width, clientY: top + 80 }))));
        }),
    );

const weeks = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun'].flatMap((month) => [1, 2, 3, 4].map((week) => `${month} ${week}`));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.prop(
    'keeps a window of numbers inside its data through any gestures, and goes back whole by one key',
    [Gestures],
    Effect.fnUntraced(function* ([gestures]) {
        const chart = yield* drawChart(ScatterCases.symbols);
        const read = () => chart.ticks('x').map(({ text }) => globalThis.Number(text));
        const whole = read();
        const play = gesture(chart);
        const seen = yield* Effect.forEach(gestures, (gestured) => Effect.map(play(gestured), read));
        assert.isAtLeast(Number.ReducerMin.combineAll(seen.flat()), whole[0] ?? 0);
        assert.isAtMost(Number.ReducerMax.combineAll(seen.flat()), whole.at(-1) ?? 0);
        assert.isAbove(Number.ReducerMin.combineAll(seen.map(({ length }) => length)), 0);
        yield* play({ key: '0', shiftKey: false });

        assert.deepStrictEqual(read(), whole);
    }, Effect.scoped),
    { arbitrary: { runs: 5 } },
);

it.live.prop(
    'draws the whole categories of the window it reports, and no other, through any gestures',
    [Gestures],
    Effect.fnUntraced(function* ([gestures]) {
        const chart = yield* drawChart(StackedBarCases.zoomed);
        const inPlot = () => {
            const { width } = chart.surface.getBoundingClientRect();
            return chart.marks().filter(({ series, left, right }) => series === 'Desktop' && left >= 0 && right <= width);
        };
        const play = gesture(chart);
        const seen = yield* Effect.forEach(gestures, (gestured) => Effect.map(play(gestured), () => ({ reported: chart.reported() ?? '', drawn: inPlot().length })));
        const [, stated] = Array.mapAccum(seen, weeks.length, (last, { reported }) => {
            const [from = 0, to = weeks.length - 1] = reported
                .replace(/^Zoom(?:ed|s) ?/v, '')
                .split(' to ')
                .filter((week) => weeks.includes(week))
                .map((week) => weeks.indexOf(week));
            const count = reported.startsWith('Zoom') ? to - from + 1 : last;
            return [count, count];
        });
        assert.deepStrictEqual(
            seen.map(({ drawn }) => drawn),
            stated,
        );
        assert.isAbove(Number.ReducerMin.combineAll(stated), 0);
        yield* play({ key: '0', shiftKey: false });

        assert.strictEqual(inPlot().length, weeks.length);
    }, Effect.scoped),
    { arbitrary: { runs: 5 } },
);

it.live(
    'moves its values with the mouse that drags them, and puts them back on Escape',
    Effect.fnUntraced(function* () {
        const chart = yield* drawChart(ScatterCases.symbols);
        const { act, keys, surface, reported, valueAt } = chart;
        surface.focus();
        yield* keys('{Home}+++');
        const start = valueAt('x', 300);
        yield* chart.drag(300, 240, 80);
        assert.approximately(valueAt('x', 240), start, 0.5);
        const settled = reported();
        const before = chart.ticks('x');
        yield* act(() => userEvent.pointer([{ target: surface, coords: { x: surface.getBoundingClientRect().left + 300, y: surface.getBoundingClientRect().top + 80 } }, { keys: '[MouseLeft>]' }, { coords: { x: surface.getBoundingClientRect().left + 360, y: surface.getBoundingClientRect().top + 80 } }]));
        assert.notDeepEqual(chart.ticks('x'), before);
        yield* keys('{Escape}');
        yield* act(() => userEvent.pointer([{ keys: '[/MouseLeft]' }]));

        assert.deepStrictEqual([chart.ticks('x'), reported()], [before, settled]);
    }),
);

it.live(
    'reads, keeps, drags and enlarges the datum under the pointer in a plane that is scaled and turned',
    Effect.fnUntraced(function* () {
        const { act, container, keys, surface, reported, tooltips } = yield* drawChart(ScatterCases.symbols);
        const centers = () =>
            [...container.querySelectorAll('[part~=Chart-marks] [data-series]')].map((mark) => {
                const { left, top, width, height } = mark.getBoundingClientRect();
                return { x: left + width / 2, y: top + height / 2 };
            });
        const position = ({ x, y }: ReturnType<typeof centers>[number]) => ({ x: x - surface.getBoundingClientRect().left, y: y - surface.getBoundingClientRect().top });
        const read = (at: ReturnType<typeof centers>[number]) =>
            Effect.andThen(
                Effect.forEach([4, 0], (aside) => act(() => userEvent.hover(surface, { position: position({ x: at.x - aside, y: at.y }) }))),
                Effect.sync(() => tooltips()[0]),
            );
        const readEach = Effect.suspend(() => Effect.forEach([5, 25, 45], (index) => read(centers()[index] ?? { x: 0, y: 0 })));
        const flat = yield* readEach;
        container.style.setProperty('scale', '0.6');
        container.style.setProperty('rotate', '20deg');
        assert.lengthOf(new Set(flat), 3);
        assert.deepStrictEqual(yield* readEach, flat);
        const held = centers()[25] ?? { x: 0, y: 0 };
        yield* act(() => userEvent.click(surface, { position: position(held) }));
        assert.match(reported() ?? '', /^Picked /v);
        yield* keys('{Escape}');

        const off = (at: typeof held) => Number.ReducerMin.combineAll(centers().map(({ x, y }) => Math.hypot(x - at.x, y - at.y)));
        yield* act(() => Promise.resolve(surface.dispatchEvent(new WheelEvent('wheel', { deltaY: -240, ctrlKey: true, bubbles: true, cancelable: true, clientX: held.x, clientY: held.y }))));
        assert.match(reported() ?? '', /^Zoom/v);
        assert.isBelow(off(held), 1);
        assert.strictEqual(yield* read(held), flat[1]);
        const target = { x: held.x + 40 * Math.cos(Math.PI / 9), y: held.y + 40 * Math.sin(Math.PI / 9) };
        yield* act(() => userEvent.dragAndDrop(surface, surface, { sourcePosition: position(held), targetPosition: position(target), steps: 6 }));

        assert.isBelow(off(target), 1.5);
        assert.strictEqual(yield* read(target), flat[1]);
    }),
);

it.live(
    'walks and lists all data by keys while a part of it is in view',
    Effect.fnUntraced(function* () {
        const chart = yield* drawChart(StackedBarCases.zoomed);
        const { act, container, keys, surface, ticks } = chart;
        surface.focus();
        yield* keys('{Home}++++++');
        assert.isBelow(ticks('x').length, weeks.length);
        const heard = yield* Effect.forEach(weeks, () => Effect.map(keys('{ArrowRight}'), () => [surface.getAttribute('aria-valuenow'), surface.getAttribute('aria-valuemax')]));
        yield* act(() => userEvent.click(container.querySelector('summary') ?? container));

        assert.deepStrictEqual(
            heard,
            weeks.map((_, index) => [`${Number.min(index + 1, weeks.length - 1)}`, `${weeks.length - 1}`]),
        );
        assert.deepStrictEqual(ticks('x').at(-1)?.text, weeks.at(-1));
        assert.lengthOf(container.querySelectorAll('tbody tr'), weeks.length);
    }),
);

it.live(
    'keeps the category it reads in view, however far keys zoom in on it',
    Effect.fnUntraced(function* () {
        const { keys, surface, reported, tooltips } = yield* drawChart(StackedBarCases.zoomed);
        surface.focus();
        const seen = yield* Effect.forEach(['{Home}{ArrowRight}{ArrowRight}', '{End}'], (walk) => Effect.map(keys(`0${walk}${'+'.repeat(10)}`), () => [tooltips()[0]?.split(' | ')[0], reported()]));

        assert.deepStrictEqual(
            seen,
            ['Jan 3', 'Jun 4'].map((week) => [week, `Zoomed ${week} to ${week}`]),
        );
    }),
);

it.live(
    'offers the way in and out by its own buttons, each off where nothing is left to do',
    Effect.fnUntraced(function* () {
        const { act, container, ticks } = yield* drawChart(StackedBarCases.zoomed);
        const button = (name: string) => Effect.fromNullishOr(container.querySelector<HTMLButtonElement>(`[part~=Chart-magnifiers] [aria-label="${name}"]`));
        const pressed = (target: HTMLButtonElement) => Effect.forEach(Array.range(1, 24), () => act(() => Promise.resolve(target.disabled || target.dispatchEvent(new MouseEvent('click', { bubbles: true })))), { discard: true });
        const [closer, farther] = yield* Effect.all([button('Zoom in'), button('Zoom out')]);
        assert.deepStrictEqual([closer.disabled, farther.disabled], [false, true]);
        yield* pressed(closer);
        assert.deepStrictEqual([ticks('x').length, closer.disabled, farther.disabled], [1, true, false]);
        yield* pressed(farther);

        assert.deepStrictEqual([closer.disabled, farther.disabled], [false, true]);
    }),
);

it.live(
    'reports a window when it changes, and none while arrows walk data that is all in view',
    Effect.fnUntraced(function* () {
        const { keys, surface, reported } = yield* drawChart(StackedBarCases.zoomed);
        surface.focus();
        yield* keys('{Home}{ArrowRight}');
        assert.match(reported() ?? '', /^Inspected/v);
        yield* keys('+');

        assert.match(reported() ?? '', /^Zoomed Jan/v);
    }),
);

it.live(
    'shows new data that lies outside the window a reader zoomed into, and keeps what is left of the window',
    Effect.fnUntraced(function* () {
        const { act, container, keys, marks, root, surface, ticks } = yield* drawChart(ScatterCases.symbols);
        const supply = (loads: readonly number[]) =>
            act(() => {
                root.send({ _tag: 'Supplied', data: { rows: loads.map((load) => ({ load, latency: 50, region: 'East' })) } });
                return vi.waitFor(() => assert.lengthOf(container.querySelectorAll('[data-ending-style]'), 0), { timeout: 5000 });
            });
        const loads = () => ticks('x').map(({ text }) => globalThis.Number(text.replace(',', '')));
        surface.focus();
        yield* keys('{Escape}+++');
        yield* supply([60, 65, 70, 100, 200]);
        assert.isAtLeast(Number.ReducerMin.combineAll(loads()), 60);
        assert.isAtMost(Number.ReducerMax.combineAll(loads()), 76);
        yield* supply([1000, 1050, 1100]);

        assert.isAtLeast(Number.ReducerMin.combineAll(loads()), 900);
        assert.lengthOf(
            marks().filter(({ left, right }) => left >= 0 && right <= surface.clientWidth),
            3,
        );
    }),
);
