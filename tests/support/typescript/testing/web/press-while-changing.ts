import { Array, Effect } from 'effect';
import type { Locator } from 'vitest/browser';

// --- [VALUES] --------------------------------------------------------------------------

const LATEST_TASK = 8;

// --- [OPERATIONS] ----------------------------------------------------------------------

const nextTask = Effect.callback<void>((resume) => {
    const { port1, port2 } = new MessageChannel();
    port1.addEventListener(
        'message',
        () => {
            port1.close();
            resume(Effect.void);
        },
        { once: true },
    );
    port1.start();
    port2.postMessage(null);
});

const pressKey = (init: KeyboardEventInit) =>
    Effect.sync(() => {
        ['keydown', 'keyup'].forEach((type) => {
            document.body.dispatchEvent(new KeyboardEvent(type, { ...init, bubbles: true, cancelable: true, composed: true }));
        });
    });

const pressWhileChanging = Effect.fnUntraced(function* ({ key, button, runs, rounds }: { readonly key: KeyboardEventInit; readonly button: Locator; readonly runs: Locator; readonly rounds: number }) {
    const press = pressKey(key);
    const changeNow = Effect.sync(() => {
        button.element().dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
    });
    const countRuns = () => Number(runs.element().textContent);
    const moments = {
        'just before the change': Effect.andThen(press, changeNow),
        'in the task of the change': Effect.andThen(changeNow, press),
        'in a microtask after it': Effect.andThen(
            Effect.andThen(
                changeNow,
                Effect.promise(() => Promise.resolve()),
            ),
            press,
        ),
        ...Object.fromEntries(Array.makeBy(LATEST_TASK, (index) => [`${index + 1} tasks after it`, changeNow.pipe(Effect.andThen(Effect.repeat(nextTask, { times: index })), Effect.andThen(press))])),
    };
    return yield* Effect.forEach(
        Object.entries(moments).flatMap((moment) => Array.replicate(moment, rounds)),
        Effect.fnUntraced(function* ([moment, act]) {
            const before = countRuns();
            yield* act;
            yield* Effect.sleep('20 millis').pipe(Effect.repeat({ times: 25, while: () => countRuns() === before }));
            yield* Effect.sleep('30 millis');
            return { moment, heard: countRuns() - before };
        }),
    ).pipe(Effect.map(Array.filter(({ heard }) => heard !== 1)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { pressWhileChanging };
