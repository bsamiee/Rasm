import { type AppHotkeys, getAppHotkeyRegistrationOptions, getHotkeyManager } from '@tanstack/hotkeys';
import { Array, Effect, Formatter, Queue, Record, Stream } from 'effect';
import { Subscription } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options {
    readonly target?: Document | HTMLElement;
    readonly exclusive?: boolean;
    readonly whileModal?: boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = <const Keys extends AppHotkeys>(keys: Keys, { target, exclusive = false, whileModal = false }: Options = {}): Stream.Stream<keyof Keys & string> =>
    Stream.callback<keyof Keys & string>((queue) => {
        const manager = getHotkeyManager();
        const scopes = Array.dedupe(Record.values(keys).flatMap(({ scope }) => Array.fromNullishOr(scope)));
        return Effect.andThen(
            Effect.forEach(scopes, (scope) =>
                Effect.acquireRelease(
                    Effect.sync(() => manager.activateScope(scope, { exclusive })),
                    (deactivate) => Effect.sync(deactivate),
                ),
            ),
            Effect.forEach(
                Record.toEntries(keys).flatMap(([id, key]) =>
                    key.hotkey === null ? [] : [{ id, hotkey: key.hotkey, options: { requireReset: true, enabled: () => whileModal || target instanceof HTMLElement || document.querySelector(':modal') === null, ...getAppHotkeyRegistrationOptions(key), ...(target !== undefined && { target }) } }],
                ),
                ({ id, hotkey, options }) =>
                    Effect.acquireRelease(
                        Effect.sync(() =>
                            manager.register(
                                hotkey,
                                () => {
                                    Queue.offerUnsafe(queue, id);
                                },
                                options,
                            ),
                        ),
                        (registration) => Effect.sync(() => registration.unregister()),
                    ),
            ),
        );
    });

const Shortcuts = Object.assign(
    <const Keys extends AppHotkeys, Message>(keys: Keys, toMessage: (id: keyof Keys & string) => Message, options?: Options): Subscription.Subscription<Message> =>
        Subscription.make(
            'Shortcuts',
            Record.toEntries(keys).flatMap(([id, { hotkey, scope = '' }]) => [id, Formatter.formatJson(hotkey), scope]),
            () => Stream.map(stream(keys, options), toMessage),
        ),
    { stream },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shortcuts };
