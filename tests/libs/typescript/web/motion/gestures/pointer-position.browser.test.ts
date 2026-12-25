import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect, Number } from 'effect';
import { TestClock } from 'effect/testing';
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
    return {
        tile,
        touch: (type: string, x: number, y: number) => tile.dispatchEvent(new PointerEvent(type, { clientX: left + x, clientY: top + y, pointerId: 7, pointerType: 'touch', isPrimary: true, buttons: type === 'pointerleave' ? 0 : 1, bubbles: type !== 'pointerleave' })),
        move: (x: number, y: number) => Effect.promise(() => userEvent.pointer([{ coords: { x: left + x, y: top + y } }])),
        read: () => ['x', 'y', 'proximity', 'presence', 'velocity-x'].map((name) => Number.round(globalThis.Number.parseFloat(getComputedStyle(tile).getPropertyValue(`--pointer-${name}`)), 2)),
    };
});

const expectEventually = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read, { timeout: 5000 }).toStrictEqual(value));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'comes to rest at the share of the element the pointer is on, and keeps that place as its presence fades',
    Effect.fnUntraced(function* () {
        const { move, read } = yield* open(PointerPositionCases.own, 'system');
        yield* move(150, 50);
        yield* expectEventually(read, [0.5, 0, 0.55, 1, 0]);
        yield* move(150, 25);
        yield* expectEventually(read, [0.5, -0.5, 0.5, 1, 0]);
        yield* move(150, 400);

        yield* expectEventually(read, [0.5, -0.5, 0, 0, 0]);
    }),
);

it.effect(
    'reads the pointer across a wider area, past its own edge',
    Effect.fnUntraced(function* () {
        const { move, read } = yield* open(PointerPositionCases.within, 'system');
        yield* move(-50, 50);
        yield* expectEventually(read, [-1.5, 0, 0, 1, 0]);
        yield* move(100, 50);

        yield* expectEventually(read, [0, 0, 1, 1, 0]);
    }),
);

it.effect(
    'stays at its center in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const { move, read } = yield* open(PointerPositionCases.own, 'reduced');
        yield* move(150, 25);
        yield* move(160, 30);

        yield* expectEventually(read, [0, 0, 0, 0, 0]);
    }),
);

it.effect(
    'follows a finger from its contact until the browser takes it or it lifts',
    Effect.fnUntraced(function* () {
        const { touch, read } = yield* open(PointerPositionCases.own, 'system');
        touch('pointerdown', 150, 50);
        yield* expectEventually(read, [0.5, 0, 0.55, 1, 0]);
        touch('pointermove', 50, 50);
        yield* Effect.promise(() => expect.poll(() => read()[4]).toBeLessThan(0));
        yield* expectEventually(read, [-0.5, 0, 0.55, 1, 0]);
        touch('pointerleave', 50, 50);

        yield* expectEventually(read, [-0.5, 0, 0, 0, 0]);
    }),
);

it.effect(
    'comes to the middle of an element the keyboard reaches, and fades as the focus goes on',
    Effect.fnUntraced(function* () {
        const { tile, move, read } = yield* open(PointerPositionCases.own, 'system');
        yield* move(-90, -40);
        yield* Effect.promise(() => userEvent.tab());
        yield* Effect.promise(() => expect.element(tile).toHaveFocus());
        yield* expectEventually(read, [0, 0, 1, 1, 0]);
        yield* Effect.promise(() => userEvent.tab());

        yield* expectEventually(read, [0, 0, 0, 0, 0]);
    }),
);

it.effect(
    'wanders once nobody has pointed for a while, without claiming a visitor, and glides to a pointer that comes back',
    Effect.fnUntraced(function* () {
        const { move, read } = yield* open(PointerPositionCases.wandering, 'system');
        yield* TestClock.adjust('1199 millis');
        assert.deepStrictEqual(read(), [0, 0, 0, 0, 0]);
        yield* TestClock.adjust('1 millis');
        yield* Effect.promise(() => expect.poll(() => read()[0]).toBeGreaterThan(0.05));
        assert.deepStrictEqual(read().slice(2, 4), [0, 0]);
        yield* move(150, 50);

        yield* expectEventually(() => read().slice(0, 4), [0.5, 0, 0.55, 1]);
    }),
);
