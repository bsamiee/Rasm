import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { Array, DateTime, Duration, Effect, Number, Stream } from 'effect';
import { HtmlMount } from 'effect/ui/html';
import { userEvent } from 'vitest/browser';
import { drawChart } from '#/fixtures/draw-chart.browser';
import { quotes } from '#/fixtures/quotes.browser';
import { LiveLineCases } from '#/live-line.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const frame = (elapsed: number) => Effect.promise(() => vi.advanceTimersByTimeAsync(elapsed));

const inView = (element: Element, expected: boolean) =>
    HtmlMount.onScreen(element, {}).pipe(
        Stream.filter((shown) => shown === expected),
        Stream.runHead,
    );

const drawFeed = Effect.fnUntraced(function* (state: typeof LiveLineCases.running) {
    yield* Effect.acquireRelease(
        Effect.sync(() => vi.useFakeTimers({ toFake: ['requestAnimationFrame', 'cancelAnimationFrame', 'performance'] })),
        () => Effect.sync(() => vi.useRealTimers()),
    );
    const { container, root, ticks } = yield* drawChart(state);
    const rows = quotes('London', 104);
    const { at } = Array.lastNonEmpty(rows);
    const line = () => container.querySelector('path[data-series][fill=none]')?.getAttribute('d') ?? '';
    return {
        container,
        moves: Effect.gen(function* () {
            const before = line();
            yield* frame(200);
            return line() !== before;
        }),
        line,
        ticks,
        ends: () => Array.map(line().split('C').slice(-2), (segment) => globalThis.Number(segment.split(',').at(-2))),
        badge: () => globalThis.Number(container.querySelector('[part~=Chart-latest]')?.textContent),
        feed: (times: readonly number[], price = 104) =>
            Effect.sync(() => {
                root.send({ _tag: 'Supplied', data: { seconds: 60, quotes: [...rows, ...times.map((time) => ({ at: DateTime.fromDateUnsafe(at).pipe(DateTime.addDuration(Duration.millis(time)), DateTime.toDateUtc), price, market: 'London' }))] } });
            }),
    };
});

const drawLive = drawFeed(LiveLineCases.running);

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'glides a pixel or two at a time and never backwards while rows arrive early and late',
    Effect.fnUntraced(function* () {
        const { ends, feed, ticks } = yield* drawLive;
        const label = ticks('x').at(-1)?.text;
        const seen = yield* Effect.forEach(
            Array.range(1, 240),
            Effect.fnUntraced(function* (tick) {
                yield* feed(
                    [400, -300, 200, 0]
                        .map((late, index) => ({ time: (index + 1) * 1000, late }))
                        .filter(({ time, late }) => time + late <= tick * 16)
                        .map(({ time }) => time),
                );
                yield* frame(16);
                return { x: ticks('x').find(({ text }) => text === label)?.x ?? 0, end: ends().at(-1) ?? 0 };
            }),
        );
        const strides = Array.zipWith(seen, seen.slice(1), (before, after) => before.x - after.x);
        const edges = seen.map(({ end }) => end);

        assert.isAbove(Number.sumAll(strides), 30);
        assert.isAtLeast(Number.ReducerMin.combineAll(strides), -0.2);
        assert.isAtMost(Number.ReducerMax.combineAll(strides), 2);
        assert.isAtLeast(Number.ReducerMin.combineAll(edges), (edges[0] ?? 0) - 1);
    }),
);

it.live(
    'stays with a feed that runs at half its speed',
    Effect.fnUntraced(function* () {
        const { ends, feed } = yield* drawLive;
        yield* Effect.forEach(Array.range(1, 8), (second) => Effect.andThen(feed(Array.makeBy(second, (index) => (index + 1) * 500)), frame(1000)), { discard: true });
        const [newest = 0, edge = 0] = ends();

        assert.isAtMost(edge - newest, 30);
    }),
);

it.live(
    'is back at the present as soon as it is in view again',
    Effect.fnUntraced(function* () {
        const { container, ends, feed, moves } = yield* drawLive;
        assert.isTrue(yield* moves);
        const since = performance.now();
        container.style.translate = '0 300vh';
        yield* inView(container, false);
        assert.isFalse(yield* moves);
        yield* frame(5000);
        yield* feed([performance.now() - since]);
        container.style.translate = '';
        yield* inView(container, true);
        assert.isTrue(yield* moves);
        const [newest = 0, edge = 0] = ends();

        assert.approximately(newest, edge, 12);
    }),
);

it.live(
    'starts over for a feed that is more than its window ahead',
    Effect.fnUntraced(function* () {
        const { ends, feed } = yield* drawLive;
        yield* frame(200);
        const before = ends().at(-1) ?? 0;
        yield* feed([120_000, 121_000]);
        yield* frame(100);

        assert.approximately(ends().at(-1) ?? 0, before, 12);
    }),
);

it.live(
    'moves its badge through the values between two prices and rests on the new one',
    Effect.fnUntraced(function* () {
        const { badge, feed } = yield* drawLive;
        yield* frame(16);
        const before = badge();
        yield* feed([500], before + 10);
        const values = yield* Effect.forEach(Array.range(1, 80), () => Effect.map(frame(16), badge));

        assert.isAbove(values.filter((value) => value > before + 1 && value < before + 9).length, 3);
        assert.approximately(values.at(-1) ?? 0, before + 10, 0.01);
    }),
);

it.live(
    'stops for a reader who pauses it, says so, and goes on from there',
    Effect.fnUntraced(function* () {
        const { container, moves } = yield* drawLive;
        const told = () => container.querySelector('output')?.textContent;
        const press = (name: string) =>
            Effect.promise(() => {
                const button = [...container.querySelectorAll('button')].find(({ textContent }) => textContent === name);
                return userEvent.click(button ?? container);
            });
        assert.isTrue(yield* moves);
        yield* press('Pause updates');
        assert.deepStrictEqual([yield* moves, told()], [false, 'Paused']);
        yield* press('Resume updates');

        assert.deepStrictEqual([yield* moves, told()], [true, 'Resumed']);
    }),
);

it.live(
    'steps once a second for a reader who asks for less motion',
    Effect.fnUntraced(function* () {
        yield* emulateMedia({ reducedMotion: 'reduce' });
        const { line } = yield* drawLive;
        yield* frame(200);
        const drawn = line();
        yield* frame(800);
        assert.strictEqual(line(), drawn);
        yield* frame(400);

        assert.notStrictEqual(line(), drawn);
    }),
);

it.live(
    'says where the newest reading is heading, beside it and aloud, and says it of no earlier one',
    Effect.fnUntraced(function* () {
        const { container, keys, surface } = yield* drawChart(LiveLineCases.paused);
        const badge = yield* Effect.fromNullishOr(container.querySelector('[part~=Chart-latest]'));
        assert.strictEqual(getComputedStyle(badge, '::after').opacity, '1');
        assert.match(surface.getAttribute('aria-valuetext') ?? '', / rising$/v);
        surface.focus();
        yield* keys('{Home}');

        assert.notMatch(surface.getAttribute('aria-valuetext') ?? '', /falling|rising/v);
    }),
);

it.live(
    'moves the part a reader zoomed into along with the time, however long the feed runs',
    Effect.fnUntraced(function* () {
        const { container, feed, line, ticks } = yield* drawFeed(LiveLineCases.zoomed);
        const surface = yield* Effect.fromNullishOr(container.querySelector<HTMLElement>('[role=slider]'));
        const farther = yield* Effect.fromNullishOr(container.querySelector<HTMLButtonElement>('[aria-label="Zoom out"]'));
        surface.focus();
        yield* Effect.promise(() => userEvent.keyboard('{Home}++++++'));
        yield* frame(16);
        const firstTicks = new Set(ticks('x').map(({ text }) => text));
        yield* Effect.forEach(Array.range(1, 20), (last) => Effect.andThen(feed(Array.range(1, last).map((second) => second * 1000)), frame(1000)), { discard: true });

        assert.isFalse(farther.disabled);
        assert.isNotEmpty(line());
        assert.isEmpty(ticks('x').filter(({ text }) => firstTicks.has(text)));
        assert.isAbove(ticks('x').length, 1);
    }),
);
