import type { CDPSession } from '@vitest/browser-playwright';
import { Array, type Duration, Effect } from 'effect';
import { cdp, type Locator } from 'vitest/browser';

// --- [VALUES] --------------------------------------------------------------------------

const MODIFIERS = ['Alt', 'Control', 'Meta', 'Shift'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Point = Pick<DOMPointReadOnly, 'x' | 'y'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const center = (locator: Locator): Point => {
    const { left, top, width, height } = locator.element().getBoundingClientRect();
    return { x: left + width / 2, y: top + height / 2 };
};

const dispatch = <Method extends Parameters<CDPSession['send']>[0]>(method: Method) => {
    const session: CDPSession = cdp();
    return (input: () => NonNullable<Parameters<typeof session.send<Method>>[1]>) => Effect.asVoid(Effect.promise(() => session.send(method, input())));
};

const toPagePoint = ({ x, y }: Point): Point => {
    const frame = window.frameElement?.getBoundingClientRect() ?? new DOMRect();
    return { x: x + frame.left, y: y + frame.top };
};

const DeviceInput = {
    touch: (locator: Locator) => {
        const touch = dispatch('Input.dispatchTouchEvent');
        const send = (type: ReturnType<Parameters<typeof touch>[0]>['type'], points: readonly Point[]) => touch(() => ({ type, touchPoints: points.map(toPagePoint) }));
        const place = Effect.sync(() => center(locator));
        const press = place.pipe(Effect.flatMap((at) => send('touchStart', [at])));
        const release = send('touchEnd', []);
        const move = Effect.fnUntraced(function* ({ x, y }: Point) {
            const from = yield* place;
            const steps = 12;
            yield* Effect.forEach(
                Array.makeBy(steps, (step) => (step + 1) / steps),
                (share) => Effect.andThen(send('touchMove', [{ x: from.x + x * share, y: from.y + y * share }]), Effect.sleep('16 millis')),
                { discard: true },
            );
        });
        return { press, move, release, tap: Effect.andThen(press, release), swipe: (offset: Point, holdFor: Duration.Input = 0) => Effect.all([press, Effect.sleep(holdFor), move(offset), release], { discard: true }) };
    },
    pen: (locator: Locator) => {
        const mouse = dispatch('Input.dispatchMouseEvent');
        type Stroke = ReturnType<Parameters<typeof mouse>[0]>;
        const send =
            (type: Stroke['type'], buttons: number) =>
            ({ x, y, force = 0 }: Point & { readonly force?: number }) =>
                mouse(() => {
                    const { left, top } = locator.element().getBoundingClientRect();
                    const action: Pick<Stroke, 'button' | 'clickCount'> = type === 'mouseMoved' ? { button: 'none', clickCount: 0 } : { button: 'left', clickCount: 1 };
                    return { type, ...toPagePoint({ x: left + x, y: top + y }), pointerType: 'pen', force, buttons, ...action };
                });
        return { hover: send('mouseMoved', 0), press: send('mousePressed', 1), move: send('mouseMoved', 1), release: send('mouseReleased', 0) };
    },
    dragFiles: (locator: Locator, files: readonly string[]) => {
        const drag = dispatch('Input.dispatchDragEvent');
        const send = (type: ReturnType<Parameters<typeof drag>[0]>['type']) => drag(() => ({ type, ...toPagePoint(center(locator)), data: { items: [], files: [...files], dragOperationsMask: 1 } }));
        return { over: Effect.andThen(send('dragEnter'), send('dragOver')), leave: send('dragCancel'), drop: send('drop') };
    },
    compose: (text: string) => ({ begin: dispatch('Input.imeSetComposition')(() => ({ text, selectionStart: text.length, selectionEnd: text.length })), end: dispatch('Input.insertText')(() => ({ text })) }),
    pressKey: ({ key, code, modifiers = [] }: { readonly key: string; readonly code: `Key${Uppercase<string>}` | `Digit${number}`; readonly modifiers?: readonly (typeof MODIFIERS)[number][] }) => {
        const input = { key, code, windowsVirtualKeyCode: code.charCodeAt(code.length - 1), modifiers: MODIFIERS.reduce((mask, name, bit) => (modifiers.includes(name) ? mask + 2 ** bit : mask), 0) };
        return Effect.andThen(
            Effect.sync(() => window.focus()),
            Effect.forEach(['rawKeyDown', 'keyUp'] as const, (type) => dispatch('Input.dispatchKeyEvent')(() => ({ type, ...input })), { discard: true }),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DeviceInput };
