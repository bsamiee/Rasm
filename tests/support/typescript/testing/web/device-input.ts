import type { CDPSession } from '@vitest/browser-playwright';
import { Array, type Duration, Effect } from 'effect';
import { cdp, type Locator } from 'vitest/browser';

// --- [TYPES] ---------------------------------------------------------------------------

interface Point {
    readonly x: number;
    readonly y: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const session = (): CDPSession => cdp();

const center = (locator: Locator): Point => {
    const { left, top, width, height } = locator.element().getBoundingClientRect();
    return { x: left + width / 2, y: top + height / 2 };
};

const toPagePoint = ({ x, y }: Point): Point => {
    const frame = window.frameElement?.getBoundingClientRect() ?? new DOMRect();
    return { x: x + frame.left, y: y + frame.top };
};

const DeviceInput = {
    touch: (locator: Locator) => {
        const send = (type: 'touchStart' | 'touchMove' | 'touchEnd', points: readonly Point[]) => Effect.asVoid(Effect.promise(() => session().send('Input.dispatchTouchEvent', { type, touchPoints: points.map(toPagePoint) })));
        const place = Effect.sync(() => center(locator));
        const press = place.pipe(Effect.flatMap((at) => send('touchStart', [at])));
        const release = send('touchEnd', []);
        const move = Effect.fnUntraced(function* ({ x, y }: Point) {
            const from = yield* place;
            yield* Effect.forEach(
                Array.makeBy(12, (step) => (step + 1) / 12),
                (share) => Effect.andThen(send('touchMove', [{ x: from.x + x * share, y: from.y + y * share }]), Effect.sleep('16 millis')),
            );
        });
        return { press, move, release, tap: Effect.andThen(press, release), swipe: (offset: Point, holdFor: Duration.Input = 0) => Effect.all([press, Effect.sleep(holdFor), move(offset), release], { discard: true }) };
    },
    pen: (locator: Locator) => {
        const send =
            (type: 'mouseMoved' | 'mousePressed' | 'mouseReleased', buttons: number) =>
            ({ x, y, force = 0 }: Point & { readonly force?: number }) =>
                Effect.asVoid(
                    Effect.promise(() => {
                        const { left, top } = locator.element().getBoundingClientRect();
                        return session().send('Input.dispatchMouseEvent', { type, ...toPagePoint({ x: left + x, y: top + y }), pointerType: 'pen', force, buttons, button: type === 'mouseMoved' ? 'none' : 'left', clickCount: type === 'mouseMoved' ? 0 : 1 });
                    }),
                );
        return { hover: send('mouseMoved', 0), press: send('mousePressed', 1), move: send('mouseMoved', 1), release: send('mouseReleased', 0) };
    },
    dragFiles: (locator: Locator, files: readonly string[]) => {
        const send = (type: 'dragEnter' | 'dragOver' | 'drop' | 'dragCancel') => Effect.asVoid(Effect.promise(() => session().send('Input.dispatchDragEvent', { type, ...toPagePoint(center(locator)), data: { items: [], files: [...files], dragOperationsMask: 1 } })));
        return { over: Effect.andThen(send('dragEnter'), send('dragOver')), leave: send('dragCancel'), drop: send('drop') };
    },
    compose: (text: string) => ({ begin: Effect.asVoid(Effect.promise(() => session().send('Input.imeSetComposition', { text, selectionStart: text.length, selectionEnd: text.length }))), end: Effect.asVoid(Effect.promise(() => session().send('Input.insertText', { text }))) }),
    pressKey: ({ key, code, modifiers = [] }: { readonly key: string; readonly code: `Key${Uppercase<string>}` | `Digit${number}`; readonly modifiers?: readonly ('Alt' | 'Control' | 'Meta' | 'Shift')[] }) =>
        Effect.andThen(
            Effect.sync(() => window.focus()),
            Effect.forEach(
                ['rawKeyDown', 'keyUp'] as const,
                (type) => Effect.promise(() => session().send('Input.dispatchKeyEvent', { type, key, code, windowsVirtualKeyCode: code.charCodeAt(code.length - 1), modifiers: (['Alt', 'Control', 'Meta', 'Shift'] as const).reduce((mask, name, bit) => (modifiers.includes(name) ? mask + 2 ** bit : mask), 0) })),
                { discard: true },
            ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DeviceInput };
