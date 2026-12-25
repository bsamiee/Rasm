import { assert, expect, it, vi } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, Fiber, Iterable, Number, Record } from 'effect';
import { page } from 'vitest/browser';
import { EdgeScrollCases } from '#/scroll/edge.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const column = page.getByTestId('column 0');

const rest = Effect.promise(() => document.body.animate([], 400).finished);

const block = (milliseconds: number) => {
    const end = performance.now() + milliseconds;
    return Iterable.some(
        Iterable.makeBy(() => performance.now()),
        (now) => now >= end,
    );
};

const open = Effect.fnUntraced(function* (state: keyof typeof EdgeScrollCases, { by = 'show', overflow = 'auto' }: { readonly by?: 'show' | 'showModal' | 'showPopover'; readonly overflow?: 'auto' | 'hidden' } = {}) {
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            document.documentElement.style.overflow = overflow;
            document.body.style.cssText = 'margin: 0; min-block-size: 3000px';
        }),
        () =>
            Effect.sync(() => {
                window.scrollTo(0, 0);
                [document.documentElement, document.body].forEach((element) => element.removeAttribute('style'));
            }),
    );
    const opened = yield* openCase(EdgeScrollCases[state], { height: 400 });
    const panel = page.getByTestId('panel').element();
    yield* Effect.sync(() => panel instanceof HTMLDialogElement && panel[by]());
    const scrolled = () => [...document.querySelectorAll<HTMLElement>('[data-testid]'), document.documentElement].flatMap((element) => (element.scrollTop === 0 && element.scrollLeft === 0 ? [] : [element.dataset['testid'] ?? 'page']));
    return { ...opened, scrolled, drag: (from: readonly [number, number], ...to: readonly (readonly [number, number])[]) => opened.pointer({ coords: { x: from[0], y: from[1] }, keys: '[MouseLeft>]' }, ...to.map(([x, y]) => ({ coords: { x, y } }))) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'holds a list still until the pointer nears an edge, then pulls it to its end, past the edge too',
    Effect.fnUntraced(function* () {
        const { drag, pointer, scrolled } = yield* open('board');
        const list = column.element();
        yield* drag([100, 190], [100, 180], [100, 165]);
        yield* rest;
        assert.deepStrictEqual(scrolled(), []);
        yield* pointer({ coords: { x: 100, y: 195 } });
        yield* Effect.promise(() => expect.poll(() => list.scrollTop).toBeGreaterThan(20));
        yield* pointer({ coords: { x: 100, y: 300 } });
        yield* Effect.promise(() => expect.poll(() => list.scrollHeight - list.clientHeight - list.scrollTop, { timeout: 20_000 }).toBeLessThan(1));
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'reports the pointer again where it rests when the list turns by the wheel',
    Effect.fnUntraced(function* () {
        const { drag, pointer, expectStatus } = yield* open('board');
        yield* drag([100, 90], [100, 95], [100, 100]);
        yield* expectStatus('Row', '0.2');
        yield* Effect.sync(() => column.element().scrollBy(0, 200));
        yield* expectStatus('Row', '0.7');
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'hands a slow pull to what lies around a list once that has come to its end',
    Effect.fnUntraced(function* () {
        const { drag, pointer, scrolled } = yield* open('tall');
        yield* Effect.sync(() => column.element().scrollTo(0, column.element().scrollHeight));
        yield* drag([100, 200], [100, 340]);
        yield* Effect.promise(() => expect.poll(scrolled).toEqual(['column 0', 'page']));
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live.each([
    { frames: 'even', lateness: 0 },
    { frames: 'every second one late', lateness: 90 },
])(
    'moves a list no faster where the browser pulls it as well, before each frame is drawn, frames $frames',
    Effect.fnUntraced(function* ({ lateness }) {
        const { drag, pointer } = yield* open('board');
        const list = column.element();
        const pulling = yield* Effect.callback<{ readonly moved: number; readonly pulled: number }>((resume) => {
            const pullOn = (start: number, begun: number, pulled: number, isLate: boolean) => (now: number) => {
                const due = Math.round((now - begun) * 0.4);
                list.scrollBy(0, due - pulled);
                block(isLate ? lateness : 0);
                const goOn = due > 400 ? () => resume(Effect.sync(() => ({ moved: list.scrollTop - start, pulled: due }))) : () => requestAnimationFrame(pullOn(start, begun, due, !isLate));
                goOn();
            };
            const waitForPull = (now: number) => {
                requestAnimationFrame(list.scrollTop > 0 ? pullOn(list.scrollTop, now, 0, false) : waitForPull);
            };
            requestAnimationFrame(waitForPull);
        }).pipe(Effect.forkScoped({ startImmediately: true }));
        yield* drag([100, 100], [100, 150], [100, 199]);
        const { moved, pulled } = yield* Fiber.join(pulling);
        yield* pointer({ keys: '[/MouseLeft]' });

        assert.isBelow(moved, pulled * 1.3);
    }),
);

it.live(
    'glides over a board that snaps from column to column, and lets it snap again after the drag',
    Effect.fnUntraced(function* () {
        const { drag, pointer } = yield* open('snapping');
        const board = page.getByTestId('board').element();
        yield* drag([200, 100], [300, 100], [390, 100]);
        const places = yield* Effect.replicateEffect(
            Effect.andThen(
                Effect.promise(() => document.body.animate([], 1).finished),
                Effect.sync(() => board.scrollLeft),
            ),
            20,
        );
        yield* pointer({ keys: '[/MouseLeft]' });
        const furthest = Number.ReducerMax.combineAll(Array.zipWith(places, places.slice(1), (one, next) => next - one));
        assert.isAbove(furthest, 0);
        assert.isBelow(furthest, 200);
        yield* Effect.promise(() => expect.poll(() => getComputedStyle(board).scrollSnapType).toBe('x mandatory'));
    }),
);

it.live.each([
    { state: 'board', from: [250, 60], to: [390, 195], scrolls: ['board', 'column 1'] },
    { state: 'mirrored', from: [700, 100], to: [510, 100], scrolls: ['board'] },
    { state: 'padded', from: [100, 40], to: [100, 110], scrolls: ['column 0'] },
    { state: 'tall', overflow: 'hidden', from: [100, 200], to: [100, 390], scrolls: ['column 0'] },
    { state: 'placed', from: [100, 290], to: [100, 375], scrolls: ['behind'] },
    { state: 'contained', from: [100, 290], to: [100, 375], scrolls: ['behind'] },
    { state: 'fixed', from: [100, 290], to: [100, 390], scrolls: ['page'] },
    { state: 'fixed', overflow: 'hidden', from: [100, 290], to: [100, 390], scrolls: [] },
    { state: 'placed', by: 'showPopover', from: [100, 290], to: [100, 390], scrolls: ['page'] },
    { state: 'fixed', by: 'showModal', from: [100, 290], to: [100, 390], scrolls: [] },
] as const)(
    'pulls $scrolls by a drag from $from to $to, $state $by $overflow',
    Effect.fnUntraced(function* ({ state, from, to, scrolls, ...opening }) {
        const { drag, pointer, scrolled } = yield* open(state, opening);
        assert.deepStrictEqual(scrolled(), []);
        yield* drag(from, to);
        yield* Effect.promise(() => expect.poll(scrolled).toEqual(scrolls));
        yield* rest;
        assert.deepStrictEqual<readonly string[]>(scrolled(), scrolls);
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live.each([
    { browser: 'Safari on a phone, whose boxes start at the visible corner', offsetTop: 300, pageTop: 300, from: 150, to: 8 },
    { browser: 'a browser whose boxes start at the corner of the page', offsetTop: 100, pageTop: 400, from: 250, to: 108 },
])(
    'pulls at the visible edge of a page zoomed in by pinch: $browser',
    Effect.fnUntraced(function* ({ offsetTop, pageTop, from, to }) {
        const { drag, pointer } = yield* open('tall');
        const list = column.element();
        yield* Effect.sync(() => {
            window.scrollTo(0, 300);
            list.scrollTo(0, list.scrollHeight);
        });
        const furthest = list.scrollTop;
        yield* Effect.acquireRelease(
            Effect.sync(() => Record.toEntries({ offsetTop, pageTop, height: 200 }).map(([name, value]) => vi.spyOn(VisualViewport.prototype, name, 'get').mockReturnValue(value))),
            (spies) => Effect.sync(() => spies.forEach((spy) => spy.mockRestore())),
        );
        yield* drag([100, from], [100, to + 40], [100, to]);
        yield* Effect.promise(() => expect.poll(() => list.scrollTop).toBeLessThan(furthest - 20));
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);
