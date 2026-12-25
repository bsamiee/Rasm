import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Array, Effect, Number } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { PanZoomCases } from '#/gestures/pan-zoom.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof PanZoomCases)[keyof typeof PanZoomCases]) {
    const container = yield* attachElement('main');
    yield* BrowserCase.mount(state, container);
    const sheet = page.getByRole('application', { name: 'Sheet' }).element();
    const corner = sheet.getBoundingClientRect();
    const drawing = page.getByRole('img', { name: 'Drawing' }).element();
    yield* Effect.promise(() => vi.waitUntil(() => sheet.matches('[style*="touch-action"]')));
    return {
        sheet,
        at: ([x, y]: readonly [number, number]) => ({ clientX: corner.left + x, clientY: corner.top + y }),
        shown: () => {
            const { left, top, width } = drawing.getBoundingClientRect();
            return [left - corner.left, top - corner.top, width / corner.width].map(Number.round(2));
        },
    };
});

const touch = (sheet: Element, type: string, pointerId: number, at: { readonly clientX: number; readonly clientY: number }) => sheet.dispatchEvent(new PointerEvent(type, { ...at, pointerId, pointerType: 'touch', isPrimary: pointerId === 1, bubbles: true, cancelable: true }));

const settles = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read).toStrictEqual(value));

const committed = () => page.getByRole('status').element().textContent;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'moves its sheet with the mouse, and reports one change once the button is up',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.moving);
        const point = (x: number, y: number) => {
            const { clientX, clientY } = at([x, y]);
            return { coords: { x: clientX, y: clientY } };
        };
        yield* Effect.promise(() => userEvent.pointer([{ target: sheet, ...point(100, 100) }, { keys: '[MouseLeft>]' }, point(130, 90), point(160, 60)]));
        yield* settles(shown, [60, -40, 1]);
        assert.strictEqual(committed(), '0');
        yield* Effect.promise(() => userEvent.pointer([{ keys: '[/MouseLeft]' }]));

        yield* settles(committed, '1');
        assert.deepStrictEqual(shown(), [60, -40, 1]);
    }),
);

it.effect(
    'keeps the point under each finger as two fingers spread and wander',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.moving);
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        touch(sheet, 'pointerdown', 2, at([200, 100]));
        touch(sheet, 'pointermove', 1, at([80, 140]));
        touch(sheet, 'pointermove', 2, at([280, 140]));

        yield* settles(shown, [-120, -60, 2]);
        touch(sheet, 'pointerup', 2, at([280, 140]));
        yield* settles(committed, '1');
        assert.deepStrictEqual(shown(), [-120, -60, 2]);
    }),
);

it.effect(
    'hands a drag over to a pinch without a jump as a second finger lands',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.moving);
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        touch(sheet, 'pointermove', 1, at([150, 100]));
        yield* settles(shown, [50, 0, 1]);
        touch(sheet, 'pointerdown', 2, at([250, 100]));

        yield* settles(committed, '1');
        assert.deepStrictEqual(shown(), [50, 0, 1]);
    }),
);

it.effect(
    'puts its sheet back and reports no change when the browser takes the pointer',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.moving);
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        touch(sheet, 'pointermove', 1, at([150, 100]));
        yield* settles(shown, [50, 0, 1]);
        touch(sheet, 'pointercancel', 1, at([150, 100]));

        yield* settles(shown, [0, 0, 1]);
        assert.strictEqual(committed(), '0');
    }),
);

it.effect(
    'zooms at the cursor by a pinch on the wheel, and leaves a drag to the page where panning is off',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.zooming);
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        touch(sheet, 'pointermove', 1, at([150, 100]));
        touch(sheet, 'pointerup', 1, at([150, 100]));
        const turns = Array.makeBy(2, () => new WheelEvent('wheel', { ...at([200, 100]), ctrlKey: true, deltaY: -25 * Math.LN2, bubbles: true, cancelable: true }));
        turns.forEach((turn) => {
            sheet.dispatchEvent(turn);
        });

        yield* settles(shown, [-200, -100, 2]);
        assert.isTrue(turns.every(({ defaultPrevented }) => defaultPrevented));
        yield* settles(committed, '1');
        assert.deepStrictEqual(shown(), [-200, -100, 2]);
    }),
);
