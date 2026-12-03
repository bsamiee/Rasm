import { Effect } from 'effect';
import { Colors } from '#/colors';
import { localize } from '#/locale';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (effect: Effect.Effect<void>): void => {
    Effect.runFork(Effect.ignoreCause(effect, { log: 'Warn' }));
};

const show = Effect.gen(function* () {
    const colors = yield* Effect.promise(() => browser.storage.sync.get<Record<string, string>>(Colors));
    document.querySelectorAll('input').forEach((input) => {
        Object.assign(input, { value: colors[input.name] });
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

localize();
run(show);

browser.storage.sync.onChanged.addListener(() => {
    run(show);
});

document.addEventListener('change', ({ target }) => {
    if (target instanceof HTMLInputElement) {
        run(Effect.promise(() => browser.storage.sync.set({ [target.name]: target.value })));
    }
});

document.addEventListener('reset', (event) => {
    event.preventDefault();
    run(Effect.promise(() => browser.storage.sync.clear()));
});
