import { Storage } from '@rasm/web-extension/storage';
import { Effect, Stream } from 'effect';
import { Defaults } from '#/defaults';

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    Object.assign(document.documentElement, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') });
    document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    document.querySelectorAll<HTMLElement>('[data-message]').forEach((element) => {
        Object.assign(element, { textContent: browser.i18n.getMessage(element.dataset['message'] ?? '') });
    });
    const stored = yield* Storage.getMany('sync', Defaults.colors, Defaults.Colors).pipe(Effect.orElseSucceed(() => Defaults.colors));
    (['seed', 'accent'] as const).forEach((name) => {
        document.getElementsByName(name).forEach((input) => {
            Object.assign(input, { defaultValue: Defaults.colors[name], value: stored[name] });
        });
    });
    yield* Effect.all(
        [
            Stream.fromEventListener<Event>(document, 'change').pipe(Stream.runForEach(({ target }) => (target instanceof HTMLInputElement ? Storage.set('sync', { [target.name]: target.value }).pipe(Effect.ignoreCause({ log: 'Warn' })) : Effect.void))),
            Stream.fromEventListener<Event>(document, 'reset').pipe(Stream.runForEach(() => Storage.clear('sync').pipe(Effect.ignoreCause({ log: 'Warn' })))),
        ],
        { concurrency: 'unbounded', discard: true },
    );
}).pipe(Effect.scoped, Effect.ignoreCause({ log: 'Warn' }));

Effect.runFork(main);
