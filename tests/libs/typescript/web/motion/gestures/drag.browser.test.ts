import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect } from 'effect';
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
    const home = card.getBoundingClientRect();
    const touch = (type: string, x: number, y: number, target: Element = card) => {
        target.dispatchEvent(new PointerEvent(type, { clientX: home.left + 10 + x, clientY: home.top + 10 + y, pointerId: 11, pointerType: 'touch', isPrimary: true, bubbles: true, cancelable: true }));
    };
    const mouse = (...actions: readonly ({ readonly x: number; readonly y: number } | string)[]) => Effect.promise(() => userEvent.pointer(actions.map((action) => (typeof action === 'string' ? { keys: action } : { coords: { x: home.left + 10 + action.x, y: home.top + 10 + action.y } }))));
    return {
        touch,
        mouse,
        flight: animationsOf(card),
        at: () => {
            const { left, top } = card.getBoundingClientRect();
            return [Math.round(left - home.left), Math.round(top - home.top)];
        },
    };
});

const settles = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read).toStrictEqual(value));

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

const flying = () => page.getByRole('group', { name: 'Card' }).element().getAnimations().length;

const heard = () => page.getByRole('status').element().textContent;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'follows the pointer inside its frame, resists past the edge, and comes back to it once released',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.framed);
        touch('pointerdown', 0, 0);
        touch('pointermove', 40, 30);
        yield* settles(at, [38, 28]);
        touch('pointermove', 40, -90);
        yield* settles(at, [38, -40]);
        touch('pointerup', 40, -90);
        yield* flight.finish;

        yield* settles(heard, 'Started Released Settled');
        assert.strictEqual(at()[1], 0);
    }),
);

it.effect(
    'slides along one axis to the rest nearest to where it was let go',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.sliding);
        touch('pointerdown', 0, 0);
        touch('pointermove', 180, 50);
        yield* settles(at, [177, 0]);
        touch('pointerup', 180, 50);
        yield* flight.finish;

        yield* settles(heard, 'Started Released Settled');
        assert.deepStrictEqual(at(), [300, 0]);
    }),
);

it.effect(
    'goes back to where it was picked up on Escape, and hears no more of that pointer',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.free);
        touch('pointerdown', 0, 0);
        touch('pointermove', 60, 40);
        yield* settles(at, [58, 38]);
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        touch('pointermove', 120, 80);
        touch('pointerup', 120, 80);
        yield* flight.finish;

        yield* settles(heard, 'Started Cancelled Settled');
        assert.deepStrictEqual(at(), [0, 0]);
    }),
);

it.effect(
    'moves to the place a button gives it, from where it is',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.sliding);
        touch('pointerdown', 0, 0);
        touch('pointermove', 200, 0);
        yield* settles(at, [197, 0]);
        touch('pointerup', 200, 0);
        yield* flight.finish;
        yield* settles(at, [300, 0]);
        yield* settles(heard, 'Started Released Settled');
        yield* press('Return the card');
        yield* settles(flying, 1);
        yield* flight.seek({ elapsed: 0 });
        assert.deepStrictEqual(at(), [300, 0]);
        yield* flight.finish;

        yield* settles(at, [0, 0]);
    }),
);

it.effect(
    'stays under a hand that catches it on its way back from past the edge',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.framed);
        touch('pointerdown', 0, 0);
        touch('pointermove', 0, -90);
        yield* settles(at, [0, -39]);
        touch('pointerup', 0, -90);
        yield* flight.seek({ elapsed: 0 });
        assert.deepStrictEqual(at(), [0, -39]);
        touch('pointerdown', 0, 0);
        touch('pointermove', 0, 4);

        yield* settles(at, [0, -38]);
    }),
);

it.effect(
    'goes on to where it was going after a press that never moved',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.sliding);
        touch('pointerdown', 0, 0);
        touch('pointermove', 200, 0);
        yield* settles(at, [197, 0]);
        touch('pointerup', 200, 0);
        yield* flight.seek({ elapsed: 0 });
        touch('pointerdown', 0, 0);
        assert.deepStrictEqual(at(), [197, 0]);
        touch('pointerup', 0, 0);
        yield* flight.finish;

        yield* settles(at, [300, 0]);
        yield* settles(heard, 'Started Released Settled');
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
        touch('pointerdown', 0, 0, handle);
        touch('pointermove', 20, 10, handle);
        yield* settles(at, [17, 9]);

        assert.strictEqual(heard(), 'Started');
    }),
);

it.effect(
    'moves a linked picture by the mouse, and opens the link by a press alone',
    Effect.fnUntraced(function* () {
        const { mouse, flight, at } = yield* open(DragCases.free);
        yield* mouse({ x: 0, y: 0 }, '[MouseLeft>]', { x: 30, y: 20 }, { x: 60, y: 40 });
        yield* settles(at, [58, 38]);
        yield* mouse('[/MouseLeft]');
        yield* flight.finish;
        yield* settles(heard, 'Started Released Settled');
        assert.strictEqual(location.hash, '');
        yield* Effect.acquireRelease(
            Effect.promise(() => userEvent.click(page.getByRole('link', { name: 'Plan' }))),
            () => Effect.sync(() => history.replaceState(null, '', location.pathname + location.search)),
        );

        yield* settles(() => location.hash, '#opened');
    }),
);

it.effect(
    'stays under the hand while it is given another place, and goes there once the hand gives up',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.free);
        touch('pointerdown', 0, 0);
        touch('pointermove', 60, 40);
        yield* settles(at, [58, 38]);
        page.getByRole('button', { name: 'Lower the card' })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true }));
        touch('pointermove', 70, 40);
        yield* settles(at, [68, 38]);
        assert.strictEqual(flying(), 0);
        globalThis.dispatchEvent(new FocusEvent('blur'));
        yield* flight.finish;

        yield* settles(heard, 'Started Cancelled Settled');
        assert.deepStrictEqual(at(), [0, 80]);
    }),
);

it.effect(
    'lands in the slot nearest to where it would have come to rest',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.slotted);
        touch('pointerdown', 0, 0);
        touch('pointermove', 150, 90);
        yield* settles(at, [147, 88]);
        touch('pointerup', 150, 90);
        yield* flight.finish;

        yield* settles(at, [200, 30]);
    }),
);

it.effect(
    'sets off from where it lies, without the way the hand went before it counted as a drag',
    Effect.fnUntraced(function* () {
        const { touch, at } = yield* open(DragCases.free);
        touch('pointerdown', 0, 0);
        touch('pointermove', 4, 0);
        yield* settles(at, [1, 0]);
        touch('pointermove', 30, 0);

        yield* settles(at, [27, 0]);
    }),
);

it.effect(
    'keeps its speed when it is sent to another place on its way',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.slotted);
        touch('pointerdown', 0, 0);
        touch('pointermove', 150, 90);
        yield* settles(heard, 'Started');
        yield* TestClock.withLive(Effect.sleep('150 millis'));
        touch('pointerup', 150, 90);
        yield* flight.seek({ progress: 0.25 });
        const [, turned = 0] = at();
        yield* press('Lower the card');
        yield* settles(() => page.getByRole('group', { name: 'Card' }).element().matches('[style*="--drag-y: 80px"]'), true);
        yield* flight.seek({ elapsed: 8 });
        assert.isBelow(at()[1] ?? 0, turned);
        yield* flight.finish;

        yield* settles(at, [0, 80]);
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
        yield* settles(heard, 'Started');
        touch('pointerup', 180, 0);
        yield* flight.finish;

        yield* nears(at, corner);
    }),
);
