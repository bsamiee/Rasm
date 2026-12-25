import { localize } from '@rasm/web-extension/localize';
import { Effect, Option, Record, Stream } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { optionColors } from '#/options/colors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const show = (colors: Effect.Success<typeof optionColors.get>) =>
    Effect.sync(() =>
        document.querySelectorAll('input').forEach((input) => {
            Object.assign(input, Option.getOrUndefined(Option.map(Record.get<string, string>(colors, input.name), (value) => ({ defaultValue: value, value }))));
        }),
    );

const showStored = Effect.flatMap(optionColors.get, show);

const report = (message: string, input?: HTMLInputElement | null) =>
    Effect.sync(() => {
        input?.setCustomValidity(message);
        input?.reportValidity();
    });

const write = <E>(change: Effect.Effect<void, E>, input?: HTMLInputElement | null) =>
    report('', input).pipe(
        Effect.andThen(change),
        Effect.andThen(showStored),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.catch(() => Effect.andThen(Effect.ignore(showStored), report(browser.i18n.getMessage('color_unsaved' satisfies keyof typeof messages), input))),
    );

const events = Stream.mergeAll(
    [
        Stream.fromEventListener<Event>(document, 'change').pipe(Stream.mapEffect(({ target }) => (target instanceof HTMLInputElement ? write(optionColors.set({ [target.name]: target.value }), target) : Effect.void))),
        Stream.fromEventListener<Event>(document, 'reset').pipe(Stream.mapEffect(() => write(optionColors.remove(), document.querySelector('input')))),
        optionColors.values.pipe(Stream.mapEffect(show)),
    ],
    { concurrency: 'unbounded' },
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

localize(document.documentElement);
document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
events.pipe(Stream.runDrain, Effect.ignoreCause({ log: 'Warn' }), Effect.runFork);
