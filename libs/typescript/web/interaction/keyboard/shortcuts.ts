import { type AppHotkey, areHotkeysEqual, getAppHotkeyRegistrationOptions, getHotkeyManager, resolveHotkeys } from '@tanstack/hotkeys';
import { Array, Effect, Formatter, Queue, Record, Stream } from 'effect';
import { Subscription } from 'effect/ui';

// --- [VALUES] --------------------------------------------------------------------------

const edits = ['Mod+A', 'Mod+C', 'Mod+X', 'Mod+V', 'Mod+Z', 'Mod+Shift+Z', 'Mod+Y'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Options {
    readonly target?: Document | HTMLElement;
    readonly exclusive?: boolean;
    readonly whileModal?: boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = <const Keys extends Readonly<Record<string, Pick<AppHotkey, 'hotkey' | 'meta' | 'scope' | 'options'>>>>(keys: Keys, { target, exclusive = false, whileModal = false }: Options = {}): Stream.Stream<keyof Keys & string> =>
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
                    key.hotkey === null
                        ? []
                        : [
                              {
                                  id,
                                  hotkey: key.hotkey,
                                  options: {
                                      requireReset: true,
                                      ignoreInputs: resolveHotkeys(key.hotkey).some((resolved) => edits.some((edit) => areHotkeysEqual(resolved, edit))) || ('auto' as const),
                                      enabled: () => whileModal || target instanceof HTMLElement || document.querySelector(':modal') === null,
                                      ...getAppHotkeyRegistrationOptions({ '~appHotkey': true, id, defaultHotkey: key.hotkey, ...key }),
                                      ...(target !== undefined && { target }),
                                  },
                              },
                          ],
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
    <const Keys extends Readonly<Record<string, Pick<AppHotkey, 'hotkey' | 'meta' | 'scope' | 'options'>>>, Message>(keys: Keys, toMessage: (id: keyof Keys & string) => Message, options?: Options): Subscription.Subscription<Message> =>
        Subscription.make(
            'Shortcuts',
            Record.toEntries(keys).flatMap(([id, { hotkey, scope = '' }]) => [id, Formatter.formatJson(hotkey), scope]),
            () => Stream.map(stream(keys, options), toMessage),
        ),
    { stream },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shortcuts };
