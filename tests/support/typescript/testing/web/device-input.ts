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

const DeviceInput = {
    touch: (locator: Locator) => {
        const send = (type: 'touchStart' | 'touchMove' | 'touchEnd', points: readonly Point[]) =>
            Effect.asVoid(
                Effect.promise(() => {
                    const frame = window.frameElement?.getBoundingClientRect() ?? new DOMRect();
                    return session().send('Input.dispatchTouchEvent', { type, touchPoints: points.map(({ x, y }) => ({ x: x + frame.left, y: y + frame.top })) });
                }),
            );
        const place = Effect.sync(() => {
            const { left, top, width, height } = locator.element().getBoundingClientRect();
            return { x: left + width / 2, y: top + height / 2 };
        });
        const press = place.pipe(Effect.flatMap((at) => send('touchStart', [at])));
        const release = send('touchEnd', []);
        return {
            press,
            release,
            tap: Effect.andThen(press, release),
            swipe: Effect.fnUntraced(function* ({ x, y }: Point, rested: Duration.Input = 0) {
                const from = yield* place;
                yield* press;
                yield* Effect.sleep(rested);
                yield* Effect.forEach(
                    Array.makeBy(12, (step) => (step + 1) / 12),
                    (share) => Effect.andThen(send('touchMove', [{ x: from.x + x * share, y: from.y + y * share }]), Effect.sleep('16 millis')),
                );
                yield* release;
            }),
        };
    },
    press: ({ key, code, modifiers = [] }: { readonly key: string; readonly code: `Key${Uppercase<string>}` | `Digit${number}`; readonly modifiers?: readonly ('Alt' | 'Control' | 'Meta' | 'Shift')[] }) =>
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
