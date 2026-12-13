import { ContentUi } from '@rasm/web-extension/content-ui';
import { Storage } from '@rasm/web-extension/storage';
import { Effect, Stream, Struct } from 'effect';
import { Defaults } from '#/defaults';

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    ContentUi.localize(document.documentElement);
    document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    const stored = yield* Storage.getMany('sync', Defaults.colors, Defaults.Colors).pipe(Effect.orElseSucceed(() => Defaults.colors));
    Struct.keys(Defaults.colors).forEach((name) => {
        document.querySelectorAll<HTMLInputElement>(`input[name="${name}"]`).forEach((node) => {
            Object.assign(node, { defaultValue: Defaults.colors[name], value: stored[name] } satisfies Partial<HTMLInputElement>);
        });
    });
    const onChange = Stream.fromEventListener<Event>(document, 'change').pipe(Stream.runForEach(({ target }) => (target instanceof HTMLInputElement ? Storage.set('sync', { [target.name]: target.value }).pipe(Effect.ignoreCause({ log: 'Warn' })) : Effect.void)));
    const onReset = Stream.fromEventListener<Event>(document, 'reset').pipe(Stream.runForEach(() => Storage.clear('sync').pipe(Effect.ignoreCause({ log: 'Warn' }))));
    yield* Effect.all([onChange, onReset], { concurrency: 'unbounded', discard: true });
}).pipe(Effect.scoped, Effect.ignoreCause({ log: 'Warn' }));

Effect.runFork(main);
