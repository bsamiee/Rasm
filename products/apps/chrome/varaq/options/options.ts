import { Effect, Stream, Struct } from 'effect';
import { localize } from '#/locale';
import { Colors } from '#/options/colors';

// --- [COMPOSITION] ---------------------------------------------------------------------

localize(document);

document.addEventListener('change', ({ target }) => {
    if (target instanceof HTMLInputElement) {
        Colors.choose({ [target.name]: target.value }).pipe(Effect.ignore({ log: 'Warn' }), Effect.runFork);
    }
});

document.addEventListener('reset', (event) => {
    event.preventDefault();
    Colors.reset.pipe(Effect.ignore({ log: 'Warn' }), Effect.runFork);
});

Colors.changes.pipe(
    Stream.runForEach((colors) =>
        Effect.sync(() => {
            Struct.keys(colors).forEach((name) => {
                const input = document.querySelector<HTMLInputElement>(`[name="${name}"]`);
                if (input !== null) {
                    input.value = colors[name];
                }
            });
        }),
    ),
    Effect.ignore({ log: 'Warn' }),
    Effect.runFork,
);
