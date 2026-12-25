import '@rasm/web-motion/styles/motion.css';
import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect, Number } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { PointerPositionCases } from '#/gestures/pointer-position.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof PointerPositionCases)[keyof typeof PointerPositionCases], policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    const container = yield* attachElement('main');
    container.dataset['motion'] = policy;
    yield* BrowserCase.mount(state, container);
    const tile = page.getByRole('img', { name: 'Tile' }).element();
    yield* Effect.promise(() => vi.waitUntil(() => tile.matches('[style*="--pointer-x"]')));
    const { left, top } = tile.getBoundingClientRect();
    return { move: (x: number, y: number) => Effect.promise(() => userEvent.pointer([{ coords: { x: left + x, y: top + y } }])), read: () => ['x', 'y', 'near', 'present'].map((name) => Number.round(globalThis.Number.parseFloat(getComputedStyle(tile).getPropertyValue(`--pointer-${name}`)), 2)) };
});

const settles = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read, { timeout: 5000 }).toStrictEqual(value));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'comes to rest at the share of the element the pointer is on, and keeps that place as its presence fades',
    Effect.fnUntraced(function* () {
        const { move, read } = yield* open(PointerPositionCases.own, 'system');
        yield* move(150, 50);
        yield* settles(read, [0.5, 0, 0.55, 1]);
        yield* move(150, 25);
        yield* settles(read, [0.5, -0.5, 0.5, 1]);
        yield* move(150, 400);

        yield* settles(read, [0.5, -0.5, 0, 0]);
    }),
);

it.effect(
    'reads the pointer across a wider area, past its own edge',
    Effect.fnUntraced(function* () {
        const { move, read } = yield* open(PointerPositionCases.within, 'system');
        yield* move(-50, 50);
        yield* settles(read, [-1.5, 0, 0, 1]);
        yield* move(100, 50);

        yield* settles(read, [0, 0, 1, 1]);
    }),
);

it.effect(
    'stays at its center in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const { move, read } = yield* open(PointerPositionCases.own, 'reduced');
        yield* move(150, 25);
        yield* move(160, 30);

        yield* settles(read, [0, 0, 0, 0]);
    }),
);
