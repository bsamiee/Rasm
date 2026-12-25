import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Array, Effect, MutableRef, Number } from 'effect';
import { TestClock } from 'effect/testing';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { PanZoomCases } from '#/gestures/pan-zoom.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const placings = [
    { way: 'at half its size', style: { scale: '0.5' } },
    { way: 'turned', style: { rotate: '20deg' } },
] as const;

const open = Effect.fnUntraced(function* (state: (typeof PanZoomCases)[keyof typeof PanZoomCases], style: Partial<CSSStyleDeclaration> = {}) {
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    const container = yield* attachElement('main');
    Object.assign(container.style, style);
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

const touch = (sheet: Element, type: string, finger: number, at: { readonly clientX: number; readonly clientY: number }) => sheet.dispatchEvent(new PointerEvent(type, { ...at, pointerId: finger + 10, pointerType: 'touch', isPrimary: finger === 1, bubbles: true, cancelable: true }));

const expectEventually = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read).toStrictEqual(value));

const nears = (read: () => readonly number[], place: readonly number[]) => Effect.promise(() => expect.poll(() => Number.ReducerMax.combineAll(Array.zipWith(read(), place, (shown, expected) => Math.abs(shown - expected)))).toBeLessThan(2));

const tapped = () => page.getByRole('note').element().textContent;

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
        yield* expectEventually(shown, [60, -40, 1]);
        assert.strictEqual(committed(), '0');
        yield* Effect.promise(() => userEvent.pointer([{ keys: '[/MouseLeft]' }]));

        yield* expectEventually(committed, '1');
        assert.deepStrictEqual(shown(), [60, -40, 1]);
        assert.strictEqual(tapped(), '0');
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

        yield* expectEventually(shown, [-120, -60, 2]);
        touch(sheet, 'pointerup', 2, at([280, 140]));
        yield* expectEventually(committed, '1');
        assert.deepStrictEqual(shown(), [-120, -60, 2]);
    }),
);

it.effect(
    'hands a drag over to a pinch without a jump as a second finger lands',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.moving);
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        touch(sheet, 'pointermove', 1, at([150, 100]));
        yield* expectEventually(shown, [50, 0, 1]);
        touch(sheet, 'pointerdown', 2, at([250, 100]));

        yield* expectEventually(committed, '1');
        assert.deepStrictEqual(shown(), [50, 0, 1]);
    }),
);

it.effect(
    'puts its sheet back and reports no change when the browser takes the pointer',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.moving);
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        touch(sheet, 'pointermove', 1, at([150, 100]));
        yield* expectEventually(shown, [50, 0, 1]);
        touch(sheet, 'pointercancel', 1, at([150, 100]));

        yield* expectEventually(shown, [0, 0, 1]);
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

        yield* expectEventually(shown, [-200, -100, 2]);
        assert.isTrue(turns.every(({ defaultPrevented }) => defaultPrevented));
        yield* expectEventually(committed, '1');
        assert.deepStrictEqual(shown(), [-200, -100, 2]);
    }),
);

it.effect(
    'turns with two fingers, around the point between them',
    Effect.fnUntraced(function* () {
        const { sheet, at } = yield* open(PanZoomCases.turning);
        const drawing = page.getByRole('img', { name: 'Drawing' }).element();
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        touch(sheet, 'pointerdown', 2, at([200, 100]));
        touch(sheet, 'pointermove', 1, at([150, 50]));
        touch(sheet, 'pointermove', 2, at([150, 150]));
        yield* expectEventually(() => {
            const { a, b, e, f } = new DOMMatrix(getComputedStyle(drawing).transform);
            return [a, b, e, f].map((value) => Number.round(value, 2) + 0);
        }, [0, 1, 250, -50]);
        touch(sheet, 'pointerup', 2, at([150, 150]));

        yield* expectEventually(committed, '1');
    }),
);

it.effect(
    'pans by the wheel while an axis has room, and leaves the wheel to the page where none has',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.scrolling);
        const turn = (deltaY: number) => {
            const event = new WheelEvent('wheel', { ...at([200, 100]), deltaY, bubbles: true, cancelable: true });
            sheet.dispatchEvent(event);
            return event.defaultPrevented;
        };
        assert.isFalse(turn(-40));
        yield* TestClock.adjust('150 millis');
        assert.deepStrictEqual([turn(40), turn(-10)], [true, true]);
        yield* expectEventually(shown, [0, -30, 1]);
        assert.strictEqual(committed(), '0');
        yield* TestClock.adjust('150 millis');

        yield* expectEventually(committed, '1');
        assert.deepStrictEqual(shown(), [0, -30, 1]);
    }),
);

it.effect(
    'puts its sheet back on Escape, which the page around it never hears, and lets a second Escape through',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.moving);
        const heard = MutableRef.make(0);
        const signal = yield* Effect.abortSignal;
        document.addEventListener(
            'keydown',
            () => {
                MutableRef.increment(heard);
            },
            { signal },
        );
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        touch(sheet, 'pointermove', 1, at([150, 100]));
        yield* expectEventually(shown, [50, 0, 1]);
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* expectEventually(shown, [0, 0, 1]);
        touch(sheet, 'pointermove', 1, at([180, 100]));
        touch(sheet, 'pointerup', 1, at([180, 100]));
        assert.strictEqual(MutableRef.get(heard), 0);
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));

        assert.strictEqual(MutableRef.get(heard), 1);
        assert.deepStrictEqual([committed(), shown()], ['0', [0, 0, 1]]);
    }),
);

it.effect(
    'leaves every press of a button beside it to that button, a click no pointer made included',
    Effect.fnUntraced(function* () {
        const { sheet } = yield* open(PanZoomCases.moving);
        const button = yield* attachElement('button', { textContent: 'Beside' });
        const pressed = MutableRef.make(0);
        button.addEventListener('click', () => {
            MutableRef.increment(pressed);
        });
        button.dispatchEvent(new MouseEvent('click', { bubbles: true, detail: 1 }));
        button.click();
        assert.strictEqual(MutableRef.get(pressed), 2);
        yield* Effect.promise(() => userEvent.dragAndDrop(sheet, sheet, { sourcePosition: { x: 20, y: 20 }, targetPosition: { x: 60, y: 40 }, steps: 4 }));
        button.dispatchEvent(new MouseEvent('click', { bubbles: true }));
        button.click();
        yield* Effect.promise(() => userEvent.click(button));

        assert.strictEqual(MutableRef.get(pressed), 5);
    }),
);

it.effect.each([{ key: 'ctrlKey' }, { key: 'metaKey' }])(
    'zooms by one step for a notch of the wheel under $key',
    Effect.fnUntraced(function* ({ key }) {
        const { sheet, shown, at } = yield* open(PanZoomCases.moving);
        sheet.dispatchEvent(new WheelEvent('wheel', { ...at([0, 0]), [key]: true, deltaY: -120, bubbles: true, cancelable: true }));

        yield* expectEventually(shown, [0, 0, Number.round(Math.sqrt(Math.E), 2)]);
        yield* expectEventually(committed, '1');
    }),
);

it.effect(
    'counts taps on a sheet that does not pan',
    Effect.fnUntraced(function* () {
        const { sheet } = yield* open(PanZoomCases.zooming);
        yield* Effect.promise(() => userEvent.dblClick(sheet));

        yield* expectEventually(tapped, '2');
        assert.strictEqual(committed(), '0');
    }),
);

it.effect(
    'runs on after a throw, and commits once where it comes to rest',
    Effect.fnUntraced(function* () {
        const { sheet, shown, at } = yield* open(PanZoomCases.coasting);
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        yield* Effect.forEach([20, 40, 60, 80], (x) => {
            touch(sheet, 'pointermove', 1, at([100 + x, 100]));
            return expectEventually(shown, [x, 0, 1]);
        });
        touch(sheet, 'pointerup', 1, at([200, 100]));
        assert.strictEqual(committed(), '0');

        yield* expectEventually(committed, '1');
        assert.isAbove(shown()[0] ?? 0, 100);
    }),
);

it.effect.each(placings)(
    'keeps the drawing under the finger and under the cursor inside a parent drawn $way',
    Effect.fnUntraced(function* ({ style }) {
        const { sheet, shown, at } = yield* open(PanZoomCases.moving, style);
        touch(sheet, 'pointerdown', 1, at([100, 100]));
        touch(sheet, 'pointermove', 1, at([150, 120]));
        yield* nears(shown, [50, 20, 1]);
        touch(sheet, 'pointercancel', 1, at([150, 120]));
        yield* nears(shown, [0, 0, 1]);
        Array.makeBy(2, () => sheet.dispatchEvent(new WheelEvent('wheel', { ...at([120, 80]), ctrlKey: true, deltaY: -50 * Math.LN2, bubbles: true, cancelable: true })));

        yield* nears(shown, [-120, -80, 2]);
    }),
);
