import { ExtensionError } from '@rasm/web-extension/errors';
import { Effect, Option, Schema } from 'effect';
import { Defaults } from '#/defaults';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLOR_KEYS = ['seed', 'accent'] as const;
const decodeColors = Schema.decodeUnknownOption(Defaults.Colors);

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    Object.assign(document.documentElement, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') });
    document.querySelectorAll<HTMLElement>('[data-message]').forEach((element) => {
        Object.assign(element, { textContent: browser.i18n.getMessage(element.dataset['message'] ?? '') });
    });
    document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    const services = yield* Effect.context();
    const fork = Effect.runForkWith(services);
    const stored = yield* ExtensionError.call('read sync colors', () => browser.storage.sync.get(Defaults.colors), { _tag: 'Unreadable' }).pipe(
        Effect.map((raw) => Option.getOrElse(decodeColors(raw), () => Defaults.colors)),
        Effect.orElseSucceed(() => Defaults.colors),
    );
    COLOR_KEYS.forEach((name) => {
        document.getElementsByName(name).forEach((input) => {
            Object.assign(input, { defaultValue: Defaults.colors[name], value: stored[name] });
        });
    });
    const onChange = ({ target }: Event): void => {
        if (target instanceof HTMLInputElement) {
            fork(
                Effect.ignoreCause(
                    ExtensionError.call('save color', () => browser.storage.sync.set({ [target.name]: target.value })),
                    { log: 'Warn' },
                ),
            );
        }
    };
    const onReset = (): void => {
        fork(
            Effect.ignoreCause(
                ExtensionError.call('reset colors', () => browser.storage.sync.clear()),
                { log: 'Warn' },
            ),
        );
    };
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            document.addEventListener('change', onChange);
            document.addEventListener('reset', onReset);
        }),
        () =>
            Effect.sync(() => {
                document.removeEventListener('change', onChange);
                document.removeEventListener('reset', onReset);
            }),
    );
    return yield* Effect.never;
}).pipe(Effect.scoped, Effect.ignoreCause({ log: 'Warn' }));

Effect.runFork(main);
