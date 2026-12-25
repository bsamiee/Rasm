import { type AppHotkey, areHotkeysEqual, getHotkeyManager, getKeyStateTracker, type HotkeyChord, isHotkeySequence, type KeyStateTrackerState, parseHotkey, type ResolvableModifier, resolveAppHotkey, resolveHotkeys, resolveModifier, validateHotkey } from '@tanstack/hotkeys';
import { createHotkeyBindings, prepareHotkeyDefinitions, subscribePublishedAppHotkeys } from '@tanstack/hotkeys/adapter';
import { Array, Effect, Formatter, MutableRef, Record, Result, type Scope, Stream, Struct } from 'effect';
import { Subscription } from 'effect/ui';
import { isForeground } from '#/focus/is-foreground';
import { SynchronousStream } from '#/synchronous-stream';

// --- [VALUES] --------------------------------------------------------------------------

const editingShortcuts = ['Mod+A', 'Mod+C', 'Mod+X', 'Mod+V', 'Mod+Z', 'Mod+Shift+Z', 'Mod+Y', 'Mod+Backspace', 'Mod+Delete', 'Alt+Backspace', 'Alt+Delete'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Keys = Record.ReadonlyRecord<string, Pick<AppHotkey, 'hotkey' | 'meta' | 'scope' | 'options'>>;

type HeldKeys = Record.ReadonlyRecord<string, { readonly hotkey: HotkeyChord | ResolvableModifier; readonly scope?: string }>;

interface Options {
    readonly target?: Document | HTMLElement;
    readonly whileModal?: boolean;
    readonly accepts?: (id: string) => boolean;
    readonly act?: (id: string) => void;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const editsText = (hotkey: AppHotkey['hotkey']): boolean => resolveHotkeys(hotkey ?? []).some((resolved) => editingShortcuts.some((edit) => areHotkeysEqual(resolved, edit)));

const bindKeys = (initialKeys: Keys, options: Options, run: (id: string, event: KeyboardEvent) => void): { readonly update: (keys: Keys) => void; readonly close: () => void } => {
    const { appHotkeys, scopes } = getHotkeyManager();
    const { target, whileModal = false, accepts = () => whileModal || target instanceof HTMLElement || scopes.state.exclusive !== null || isForeground(document.body) } = options;
    const latestKeys = MutableRef.make(initialKeys);
    const acceptedIds = MutableRef.make<ReadonlySet<string>>(new Set());
    const accept = (id: string) => {
        const isAccepted = accepts(id);
        const otherIds = [...MutableRef.get(acceptedIds)].filter((acceptedId) => acceptedId !== id);
        MutableRef.set(acceptedIds, new Set(isAccepted ? [...otherIds, id] : otherIds));
        return isAccepted;
    };
    const { update, destroy } = createHotkeyBindings();
    const sync = () => {
        update(
            Record.toEntries(MutableRef.get(latestKeys)).flatMap(([id, key]) => {
                const app = resolveAppHotkey({ '~appHotkey': true, id, defaultHotkey: key.hotkey, ...key }, appHotkeys.state);
                const { requireReset = true, preventDefault = true, stopPropagation = true, eventType } = app.options ?? {};
                const isChord = eventType !== 'keyup' && !resolveHotkeys(app.hotkey ?? []).some(isHotkeySequence);
                const callback = (event: KeyboardEvent) => {
                    const isTaken = event.repeat ? MutableRef.get(acceptedIds).has(id) : accept(id);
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
    sync();
    return {
        update: (keys) => {
            MutableRef.set(latestKeys, keys);
            sync();
        },
        close: () => {
            unfollow();
            destroy();
        },
    };
};

const isModifier = (hotkey: HotkeyChord | ResolvableModifier): hotkey is ResolvableModifier => validateHotkey(hotkey).errors.some(({ reason }) => reason === 'modifier-only');

const holds = ({ heldKeys, heldCodes }: KeyStateTrackerState, chord: HotkeyChord) => {
    const { ctrl, alt, shift, meta, key, code } = parseHotkey(chord);
    const modifiers = Struct.keys({ ...(ctrl && { Control: ctrl }), ...(alt && { Alt: alt }), ...(shift && { Shift: shift }), ...(meta && { Meta: meta }) });
    return modifiers.every((name) => heldKeys.includes(name)) && (code === undefined ? heldKeys.includes(key) : Record.values(heldCodes).includes(code));
};

const bindHeldKeys = (rows: HeldKeys, options: Options, emit: (change: { readonly id: string; readonly isHeld: boolean }) => void): (() => void) => {
    const { store } = getKeyStateTracker();
    const down = MutableRef.make<readonly string[]>([]);
    const change = (next: readonly string[]) => {
        const last = MutableRef.getAndSet(down, next);
        [...Array.difference(last, next).map((id) => ({ id, isHeld: false })), ...Array.difference(next, last).map((id) => ({ id, isHeld: true }))].forEach(emit);
    };
    const [chords, alone] = Record.partition(rows, ({ hotkey, ...row }) => (isModifier(hotkey) ? Result.fail({ ...row, name: resolveModifier(hotkey) }) : Result.succeed({ ...row, hotkey })));
    const { close } = bindKeys(chords, options, (id) => change([...MutableRef.get(down), id]));
    const subscription = store.subscribe(() => {
        const { state } = store;
        const { heldKeys } = state;
        const wasHeld = (id: string) => MutableRef.get(down).includes(id);
        const heldChords = Record.filter(chords, ({ hotkey }, id) => wasHeld(id) && holds(state, hotkey));
        const heldModifiers = Record.filter(alone, ({ name, scope }, id) => heldKeys.includes(name) && (wasHeld(id) || (heldKeys.length === 1 && getHotkeyManager().isScopeActive(scope))));
        change([...Record.keys(heldChords), ...Record.keys(heldModifiers)]);
    });
    return () => {
        subscription.unsubscribe();
        close();
    };
};

const listen = <const Rows extends Keys>(keys: Rows, options: Options = {}, changes: Stream.Stream<Keys> = Stream.empty): Effect.Effect<Stream.Stream<{ readonly id: keyof Rows & string; readonly repeat: boolean }>, never, Scope.Scope> =>
    SynchronousStream.listen<{ readonly id: string; readonly repeat: boolean }>((emit) =>
        Effect.acquireRelease(
            Effect.sync(() =>
                bindKeys(keys, options, (id, { repeat }) => {
                    options.act?.(id);
                    emit({ id, repeat });
                }),
            ),
            ({ close }) => Effect.sync(close),
        ).pipe(Effect.flatMap(({ update }) => Effect.forkScoped(Stream.runForEach(changes, (nextKeys) => Effect.sync(() => update(nextKeys)))))),
    );

const subscribe = <Rows extends Record.ReadonlyRecord<string, object>, Change, Message>(name: string, rows: Rows, toMessage: (change: Change) => Message, options: Options, bind: (emit: (change: Change) => void) => () => void): Subscription.Subscription<Message> =>
    Subscription.direct<(change: Change) => Message, Message>(name, [Formatter.formatJson(rows), options.whileModal ?? false], toMessage, (_context, { emit, enter }) => bind((change) => enter((toLatestMessage) => emit(toLatestMessage(change)))));

const Shortcuts = Object.assign(<const Rows extends Keys, Message>(keys: Rows, toMessage: (id: keyof Rows & string) => Message, options: Options = {}): Subscription.Subscription<Message> => subscribe<Rows, string, Message>('Shortcuts', keys, toMessage, options, (emit) => bindKeys(keys, options, emit).close), {
    editsText,
    listen,
    stream: <const Rows extends Keys>(keys: Rows, options?: Options, changes?: Stream.Stream<Keys>) => SynchronousStream.unwrap(listen(keys, options, changes)),
    hold: <const Rows extends HeldKeys, Message>(rows: Rows, toMessage: (change: { readonly id: keyof Rows & string; readonly isHeld: boolean }) => Message, options: Options = {}): Subscription.Subscription<Message> =>
        subscribe<Rows, { readonly id: string; readonly isHeld: boolean }, Message>('Shortcuts.hold', rows, toMessage, options, (emit) => bindHeldKeys(rows, options, emit)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shortcuts };
