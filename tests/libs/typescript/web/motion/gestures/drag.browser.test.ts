import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { DragCases } from '#/gestures/drag.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof DragCases)[keyof typeof DragCases]) {
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    const container = yield* attachElement('main');
    yield* BrowserCase.mount(state, container);
    const card = page.getByRole('img', { name: 'Card' }).element();
    yield* Effect.promise(() => vi.waitUntil(() => card.matches('[style*="--drag-x"]')));
    const home = card.getBoundingClientRect();
    const touch = (type: string, x: number, y: number, target: Element = card) => {
        target.dispatchEvent(new PointerEvent(type, { clientX: home.left + 10 + x, clientY: home.top + 10 + y, pointerId: 1, pointerType: 'touch', isPrimary: true, bubbles: true, cancelable: true }));
    };
    return {
        touch,
        flight: animationsOf(card),
        at: () => {
            const { left, top } = card.getBoundingClientRect();
            return [Math.round(left - home.left), Math.round(top - home.top)];
        },
    };
});

const settles = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read).toStrictEqual(value));

const heard = () => page.getByRole('status').element().textContent;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'follows the pointer inside its frame, resists past the edge, and comes back to it once released',
    Effect.fnUntraced(function* () {
        const { touch, flight, at } = yield* open(DragCases.framed);
        touch('pointerdown', 0, 0);
        touch('pointermove', 40, 30);
        yield* settles(at, [40, 30]);
        touch('pointermove', 40, -90);
        yield* settles(at, [40, -40]);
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
        yield* settles(at, [180, 0]);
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
        yield* settles(at, [60, 40]);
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
        yield* settles(at, [200, 0]);
        touch('pointerup', 200, 0);
        yield* flight.finish;
        yield* settles(at, [300, 0]);
        yield* settles(heard, 'Started Released Settled');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Return the card' })));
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
        yield* settles(at, [0, -40]);
        touch('pointerup', 0, -90);
        yield* flight.seek({ elapsed: 0 });
        assert.deepStrictEqual(at(), [0, -40]);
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
        yield* settles(at, [200, 0]);
        touch('pointerup', 200, 0);
        yield* flight.seek({ elapsed: 0 });
        touch('pointerdown', 0, 0);
        assert.deepStrictEqual(at(), [200, 0]);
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
        yield* settles(at, [20, 10]);

        assert.strictEqual(heard(), 'Started');
    }),
);
