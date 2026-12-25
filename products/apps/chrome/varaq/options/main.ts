import { localize } from '@rasm/web-extension/localize';
import { ExtensionStorage } from '@rasm/web-extension/storage';
import { Effect, Stream, Struct } from 'effect';
import { Defaults } from '#/defaults';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const main = Effect.gen(function* () {
    localize(document.documentElement);
    document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    const colors = new ExtensionStorage({ area: 'sync', schema: Defaults.Colors });
    const stored = yield* colors.get.pipe(Effect.orElseSucceed(() => Defaults.colors));
    Struct.keys(Defaults.colors).forEach((name) =>
        document.querySelectorAll<HTMLInputElement>(`input[name="${name}"]`).forEach((node) => {
            Object.assign(node, { defaultValue: Defaults.colors[name], value: stored[name] } satisfies Partial<HTMLInputElement>);
        }),
    );
    const onChange = Stream.fromEventListener<Event>(document, 'change').pipe(Stream.runForEach(({ target }) => (target instanceof HTMLInputElement ? colors.set({ [target.name]: target.value }).pipe(Effect.ignoreCause({ log: 'Warn' })) : Effect.void)));
    const onReset = Stream.fromEventListener<Event>(document, 'reset').pipe(Stream.runForEach(() => colors.remove().pipe(Effect.ignoreCause({ log: 'Warn' }))));
    yield* Effect.all([onChange, onReset], { concurrency: 'unbounded', discard: true });
}).pipe(Effect.scoped, Effect.ignoreCause({ log: 'Warn' }));

Effect.runFork(main);
