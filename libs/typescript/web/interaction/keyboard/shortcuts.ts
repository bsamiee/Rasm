import { type AppHotkey, areHotkeysEqual, getHotkeyManager, getKeyStateTracker, type HotkeyChord, isHotkeySequence, type KeyStateTrackerState, parseHotkey, type ResolvableModifier, resolveAppHotkey, resolveHotkeys, resolveModifier, validateHotkey } from '@tanstack/hotkeys';
import { createHotkeyBindings, prepareHotkeyDefinitions, subscribePublishedAppHotkeys } from '@tanstack/hotkeys/adapter';
import { Array, Effect, Formatter, MutableRef, Queue, Record, Result, Stream, Struct } from 'effect';
import { Subscription } from 'effect/ui';
import { isForeground } from '#/focus/is-foreground';

// --- [VALUES] --------------------------------------------------------------------------

const editingShortcuts = ['Mod+A', 'Mod+C', 'Mod+X', 'Mod+V', 'Mod+Z', 'Mod+Shift+Z', 'Mod+Y', 'Mod+Backspace', 'Mod+Delete', 'Alt+Backspace', 'Alt+Delete'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Keys = Record.ReadonlyRecord<string, Pick<AppHotkey, 'hotkey' | 'meta' | 'scope' | 'options'>>;

type HeldKeys = Record.ReadonlyRecord<string, { readonly hotkey: HotkeyChord | ResolvableModifier; readonly scope?: string }>;

interface Options {
    readonly target?: Document | HTMLElement;
    readonly whileModal?: boolean;
    readonly accepts?: (id: string) => boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const editsText = (hotkey: AppHotkey['hotkey']): boolean => resolveHotkeys(hotkey ?? []).some((resolved) => editingShortcuts.some((edit) => areHotkeysEqual(resolved, edit)));

const bind = Effect.fnUntraced(function* (keys: Keys, options: Options, run: (id: string, event: KeyboardEvent) => void) {
    const { appHotkeys, scopes } = getHotkeyManager();
    const { target, whileModal = false, accepts = () => whileModal || target instanceof HTMLElement || scopes.state.exclusive !== null || isForeground(document.body) } = options;
    const { update, destroy } = createHotkeyBindings();
    const sync = () => {
        update(
            Record.toEntries(keys).flatMap(([id, key]) => {
                const app = resolveAppHotkey({ '~appHotkey': true, id, defaultHotkey: key.hotkey, ...key }, appHotkeys.state);
                const { requireReset = true, preventDefault = true, stopPropagation = true, eventType } = app.options ?? {};
                const isChord = eventType !== 'keyup' && !resolveHotkeys(app.hotkey ?? []).some(isHotkeySequence);
                const isAccepted = MutableRef.make(false);
                const callback = (event: KeyboardEvent) => {
                    const isTaken = event.repeat ? MutableRef.get(isAccepted) : MutableRef.setAndGet(isAccepted, accepts(id));
                    const cancels = isTaken ? preventDefault !== false : preventDefault === 'always';
                    (cancels ? event : undefined)?.preventDefault();
                    (isTaken && stopPropagation ? event : undefined)?.stopPropagation();
                    (isTaken && !(requireReset && event.repeat) ? run : undefined)?.(id, event);
                };
                const manual = isChord ? { requireReset: false, preventDefault: false, stopPropagation: false } : {};
                return prepareHotkeyDefinitions<Document | HTMLElement>([{ hotkey: app, callback, options: manual }], { defaults: { ignoreInputs: editsText(app.hotkey) || 'auto', ...(target !== undefined && { target }) } });
            }),
        );
    };
    const unfollow = subscribePublishedAppHotkeys(sync);
    yield* Effect.addFinalizer(() =>
        Effect.sync(() => {
            unfollow();
            destroy();
        }),
    );
    sync();
});

const stream = <const Rows extends Keys>(keys: Rows, options: Options = {}): Stream.Stream<{ readonly id: keyof Rows & string; readonly repeat: boolean }> =>
    Stream.callback<{ readonly id: string; readonly repeat: boolean }>((queue) =>
        bind(keys, options, (id, { repeat }) => {
            Queue.offerUnsafe(queue, { id, repeat });
        }),
    );

const isModifier = (hotkey: HotkeyChord | ResolvableModifier): hotkey is ResolvableModifier => validateHotkey(hotkey).errors.some(({ reason }) => reason === 'modifier-only');

const holds = ({ heldKeys, heldCodes }: KeyStateTrackerState, chord: HotkeyChord) => {
    const { ctrl, alt, shift, meta, key, code } = parseHotkey(chord);
    const modifiers = Struct.keys({ ...(ctrl && { Control: ctrl }), ...(alt && { Alt: alt }), ...(shift && { Shift: shift }), ...(meta && { Meta: meta }) });
    return modifiers.every((name) => heldKeys.includes(name)) && (code === undefined ? heldKeys.includes(key) : Record.values(heldCodes).includes(code));
};

const holdStream = <const Rows extends HeldKeys>(rows: Rows, options: Options = {}): Stream.Stream<{ readonly id: keyof Rows & string; readonly isHeld: boolean }> =>
    Stream.callback<{ readonly id: string; readonly isHeld: boolean }>((queue) =>
        Effect.gen(function* () {
            const { store } = getKeyStateTracker();
            const down = MutableRef.make<readonly string[]>([]);
            const change = (next: readonly string[]) => {
                const last = MutableRef.getAndSet(down, next);
                Queue.offerAllUnsafe(queue, [...Array.difference(last, next).map((id) => ({ id, isHeld: false })), ...Array.difference(next, last).map((id) => ({ id, isHeld: true }))]);
            };
            const [chords, alone] = Record.partition(rows, ({ hotkey, ...row }) => (isModifier(hotkey) ? Result.fail({ ...row, name: resolveModifier(hotkey) }) : Result.succeed({ ...row, hotkey })));
            const follow = () => {
                const { state } = store;
                const { heldKeys } = state;
                const wasHeld = (id: string) => MutableRef.get(down).includes(id);
                const heldChords = Record.filter(chords, ({ hotkey }, id) => wasHeld(id) && holds(state, hotkey));
                const heldModifiers = Record.filter(alone, ({ name, scope }, id) => heldKeys.includes(name) && (wasHeld(id) || (heldKeys.length === 1 && getHotkeyManager().isScopeActive(scope))));
                change([...Record.keys(heldChords), ...Record.keys(heldModifiers)]);
            };
            yield* bind(chords, options, (id) => change([...MutableRef.get(down), id]));
            yield* Effect.acquireRelease(
                Effect.sync(() => store.subscribe(follow)),
                (subscription) => Effect.sync(() => subscription.unsubscribe()),
            );
        }),
    );

const Shortcuts = Object.assign(
    <const Rows extends Keys, Message>(keys: Rows, toMessage: (id: keyof Rows & string) => Message, options: Options = {}): Subscription.Subscription<Message> => Subscription.make('Shortcuts', [Formatter.formatJson(keys), options.whileModal ?? false], () => Stream.map(stream(keys, options), ({ id }) => toMessage(id))),
    {
        editsText,
        stream,
        hold: Object.assign(
            <const Rows extends HeldKeys, Message>(rows: Rows, toMessage: (change: { readonly id: keyof Rows & string; readonly isHeld: boolean }) => Message, options: Options = {}): Subscription.Subscription<Message> =>
                Subscription.make('Shortcuts.hold', [Formatter.formatJson(rows), options.whileModal ?? false], () => Stream.map(holdStream(rows, options), toMessage)),
            { stream: holdStream },
        ),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shortcuts };
