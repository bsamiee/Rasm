import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Effect, Record } from 'effect';
import { TestClock } from 'effect/testing';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { DragCases } from '#/gestures/drag.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const placings = [
    { way: 'at half its size', style: { scale: '0.5' }, corner: [150, 0] },
    { way: 'turned', style: { rotate: '20deg' }, corner: [282, 103] },
] as const;

const open = Effect.fnUntraced(function* (state: (typeof DragCases)[keyof typeof DragCases], style: Partial<CSSStyleDeclaration> = {}) {
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    const container = yield* attachElement('main');
    Object.assign(container.style, style);
    yield* BrowserCase.mount(state, container);
    const card = page.getByRole('group', { name: 'Card' }).element();
    yield* Effect.promise(() => vi.waitUntil(() => card.matches('[style*="--drag-x"]')));
    const startBox = card.getBoundingClientRect();
    const touch = (type: string, x: number, y: number, { target = card, timeStamp }: { readonly target?: Element; readonly timeStamp?: number } = {}) => {
        const event = new PointerEvent(type, { clientX: startBox.left + 10 + x, clientY: startBox.top + 10 + y, pointerId: 11, pointerType: 'touch', isPrimary: true, bubbles: true, cancelable: true });
        target.dispatchEvent(timeStamp === undefined ? event : Object.defineProperty(event, 'timeStamp', { value: timeStamp }));
    };
    const mouse = (...actions: readonly ({ readonly x: number; readonly y: number } | string)[]) => Effect.promise(() => userEvent.pointer(actions.map((action) => (typeof action === 'string' ? { keys: action } : { coords: { x: startBox.left + 10 + action.x, y: startBox.top + 10 + action.y } }))));
    return {
        touch,
        mouse,
        flight: animationsOf(card),
        at: () => {
            const { left, top } = card.getBoundingClientRect();
            return [Math.round(left - startBox.left), Math.round(top - startBox.top)];
        },
    };
});

const expectEventually = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read).toStrictEqual(value));

const nears = (read: () => readonly number[], [x, y]: readonly [number, number]) =>
    Effect.promise(() =>
        expect
            .poll(() => {
                const [left = 0, top = 0] = read();
                return Math.hypot(left - x, top - y);
            })
            .toBeLessThan(2),
    );

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name })));

const slowDown = attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('1 minute', [0.4, 0, 0.6, 1])) }).toCss() });

const flying = () => page.getByRole('group', { name: 'Card' }).element().getAnimations().length;

const reports = () => page.getByRole('status').element().textContent;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'follows the pointer inside its frame, resists past the edge, and comes back to it once released',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.framed);
        touch('pointerdown', 0, 0);
        touch('pointermove', 40, 30);
        yield* expectEventually(at, [38, 28]);
        touch('pointermove', 40, -90);
        yield* expectEventually(at, [38, -40]);
        touch('pointerup', 40, -90);
        yield* flight.finish;

        yield* expectEventually(reports, 'Started Released Settled');
        assert.strictEqual(at()[1], 0);
    }),
);

it.effect.each([
    { page: 'draws no frame after its last move', moveTimes: [10], isDrawn: false },
    { page: 'draws its last move just before the release', moveTimes: [10], isDrawn: true },
    { page: 'hears it move on the spot as it lets go', moveTimes: [10, 138], isDrawn: false },
])(
    'stays where a hand rested before it let go, on a page that $page',
    Effect.fnUntraced(function* ({ moveTimes, isDrawn }) {
        const { touch, flight, at } = yield* open(DragCases.free);
        const startTime = performance.now();
        const clock = vi.spyOn(performance, 'now');
        const touchAt = (type: string, x: number, y: number, time: number) =>
            Effect.promise(() => {
                clock.mockReturnValue(startTime + time);
                touch(type, x, y, { timeStamp: startTime + time });
                return Promise.resolve();
            });
        yield* touchAt('pointerdown', 0, 0, 0);
        yield* Effect.forEach(moveTimes, (time) => touchAt('pointermove', 160, 120, time));
        clock.mockReturnValue(startTime + 138);
        yield* isDrawn ? expectEventually(at, [158, 118]) : Effect.void;
        yield* touchAt('pointerup', 160, 120, 140);
        clock.mockRestore();
        yield* flight.finish;

        yield* expectEventually(reports, 'Started Released Settled');
        assert.deepStrictEqual(at(), [158, 118]);
    }),
);

it.effect(
    'slides along one axis to the rest nearest to where it was let go',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.sliding);
        touch('pointerdown', 0, 0);
        touch('pointermove', 180, 50);
        yield* expectEventually(at, [177, 0]);
        touch('pointerup', 180, 50);
        yield* flight.finish;

        yield* expectEventually(reports, 'Started Released Settled');
        assert.deepStrictEqual(at(), [300, 0]);
    }),
);

it.effect(
    'goes back to where it was picked up on Escape, and hears no more of that pointer',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.free);
        touch('pointerdown', 0, 0);
        touch('pointermove', 60, 40);
        yield* expectEventually(at, [58, 38]);
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        touch('pointermove', 120, 80);
        touch('pointerup', 120, 80);
        yield* flight.finish;

        yield* expectEventually(reports, 'Started Cancelled Settled');
        assert.deepStrictEqual(at(), [0, 0]);
    }),
);

it.effect(
    'moves to the place a button gives it, from where it is',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.sliding);
        touch('pointerdown', 0, 0);
        touch('pointermove', 200, 0);
        yield* expectEventually(at, [197, 0]);
        touch('pointerup', 200, 0);
        yield* flight.finish;
        yield* expectEventually(at, [300, 0]);
        yield* expectEventually(reports, 'Started Released Settled');
        yield* slowDown;
        yield* press('Return the card');
        yield* expectEventually(flying, 1);
        yield* flight.seek({ elapsed: 0 });
        assert.deepStrictEqual(at(), [300, 0]);
        yield* flight.finish;

        yield* expectEventually(at, [0, 0]);
    }),
);

it.effect(
    'stays under a hand that catches it on its way back from past the edge',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.framed);
        touch('pointerdown', 0, 0);
        touch('pointermove', 0, -90);
        yield* expectEventually(at, [0, -39]);
        touch('pointerup', 0, -90);
        yield* flight.seek({ elapsed: 0 });
        assert.deepStrictEqual(at(), [0, -39]);
        touch('pointerdown', 0, 0);
        touch('pointermove', 0, 4);

        yield* expectEventually(at, [0, -38]);
    }),
);

it.effect(
    'goes on to where it was going after a press that never moved',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.sliding);
        touch('pointerdown', 0, 0);
        touch('pointermove', 200, 0);
        yield* expectEventually(at, [197, 0]);
        touch('pointerup', 200, 0);
        yield* flight.seek({ elapsed: 0 });
        touch('pointerdown', 0, 0);
        assert.deepStrictEqual(at(), [197, 0]);
        touch('pointerup', 0, 0);
        yield* flight.finish;

        yield* expectEventually(at, [300, 0]);
        yield* expectEventually(reports, 'Started Released Settled');
    }),
);

it.effect(
    'moves by its handle alone where it has one',
    Effect.fnUntraced(function* () {
        const { touch, at } = yield* open(DragCases.handled);
        const handle = document.querySelector('[data-handle]') ?? document.body;
        touch('pointerdown', 0, 30);
        touch('pointermove', 50, 30);
        touch('pointerup', 50, 30);
        touch('pointerdown', 0, 0, { target: handle });
        touch('pointermove', 20, 10, { target: handle });
        yield* expectEventually(at, [17, 9]);
        yield* expectEventually(reports, 'Started');
    }),
);

it.effect(
    'moves a linked picture by the mouse, and opens the link by a press alone',
    Effect.fnUntraced(function* () {
        const { mouse, flight, at } = yield* open(DragCases.free);
        yield* mouse({ x: 0, y: 0 }, '[MouseLeft>]', { x: 30, y: 20 }, { x: 60, y: 40 });
        yield* expectEventually(at, [58, 38]);
        yield* mouse('[/MouseLeft]');
        yield* flight.finish;
        yield* expectEventually(reports, 'Started Released Settled');
        assert.strictEqual(location.hash, '');
        yield* Effect.acquireRelease(
            Effect.promise(() => userEvent.click(page.getByRole('link', { name: 'Plan' }))),
            () => Effect.sync(() => history.replaceState(null, '', location.pathname + location.search)),
        );

        yield* expectEventually(() => location.hash, '#opened');
    }),
);

it.effect(
    'stays under the hand while it is given another place, and goes there once the hand gives up',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.free);
        touch('pointerdown', 0, 0);
        touch('pointermove', 60, 40);
        yield* expectEventually(at, [58, 38]);
        page.getByRole('button', { name: 'Lower the card' })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true }));
        touch('pointermove', 70, 40);
        yield* expectEventually(at, [68, 38]);
        assert.strictEqual(flying(), 0);
        globalThis.dispatchEvent(new FocusEvent('blur'));
        yield* flight.finish;

        yield* expectEventually(reports, 'Started Cancelled Settled');
        assert.deepStrictEqual(at(), [0, 80]);
    }),
);

it.effect(
    'lands in the slot nearest to where it would have come to rest',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.slotted);
        touch('pointerdown', 0, 0);
        touch('pointermove', 150, 90);
        yield* expectEventually(at, [147, 88]);
        touch('pointerup', 150, 90);
        yield* flight.finish;

        yield* expectEventually(at, [200, 30]);
    }),
);

it.effect(
    'sets off from where it lies, without the way the hand went before it counted as a drag',
    Effect.fnUntraced(function* () {
        const { touch, at } = yield* open(DragCases.free);
        touch('pointerdown', 0, 0);
        touch('pointermove', 4, 0);
        yield* expectEventually(at, [1, 0]);
        touch('pointermove', 30, 0);

        yield* expectEventually(at, [27, 0]);
    }),
);

it.effect(
    'keeps its speed when it is sent to another place on its way',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.slotted);
        touch('pointerdown', 0, 0);
        touch('pointermove', 150, 90);
        yield* expectEventually(reports, 'Started');
        yield* TestClock.withLive(Effect.sleep('150 millis'));
        touch('pointerup', 150, 90);
        yield* flight.seek({ progress: 0.25 });
        const [, turned = 0] = at();
        yield* slowDown;
        yield* press('Lower the card');
        yield* expectEventually(() => page.getByRole('group', { name: 'Card' }).element().matches('[style*="--drag-y: 80px"]'), true);
        yield* flight.seek({ elapsed: 8 });
        assert.isBelow(at()[1] ?? 0, turned);
        yield* flight.finish;

        yield* expectEventually(at, [0, 80]);
    }),
);

it.effect.each(placings)(
    'stays under the finger inside a parent drawn $way',
    Effect.fnUntraced(function* ({ style }) {
        const { touch, at } = yield* open(DragCases.framed, style);
        touch('pointerdown', 0, 0);
        touch('pointermove', 40, 30);

        yield* nears(at, [38, 28]);
    }),
);

it.effect.each(placings)(
    'rests at the edge of its frame inside a parent drawn $way',
    Effect.fnUntraced(function* ({ style, corner }) {
        const { touch, flight, at } = yield* open(DragCases.sliding, style);
        touch('pointerdown', 0, 0);
        touch('pointermove', 180, 0);
        yield* expectEventually(reports, 'Started');
        touch('pointerup', 180, 0);
        yield* flight.finish;

        yield* nears(at, corner);
    }),
);
