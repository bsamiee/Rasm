import {
    type AppHotkeyBinding,
    type AppHotkeyInput,
    areHotkeysEqual,
    defineAppHotkeys,
    detectPlatform,
    getHotkeyManager,
    getKeyStateTracker,
    HOTKEY_PLATFORMS,
    type HotkeyCallbackContext,
    isHotkeySequence,
    isModifierKey,
    type KeyStateTrackerState,
    normalizeKeyName,
    type ResolvableModifier,
    resolveAppHotkey,
    resolveHotkeys,
    resolveModifier,
} from '@tanstack/hotkeys';
import { createHotkeyBindings, prepareHotkeyDefinitions, subscribePublishedAppHotkeys } from '@tanstack/hotkeys/adapter';
import { Effect, Formatter, HashSet, MutableRef, Predicate, Record, Result, Schema, type Scope, Stream, Struct } from 'effect';
import { Subscription } from 'effect/ui';
import { isForeground } from '#/focus/is-foreground';
import { ShortcutRecording } from '#/keyboard/recording';
import { SynchronousStream } from '#/synchronous-stream';

// --- [VALUES] --------------------------------------------------------------------------

const editingShortcuts = ['Mod+A', 'Mod+C', 'Mod+X', 'Mod+V', 'Mod+Z', 'Mod+Shift+Z', 'Mod+Y', 'Mod+Backspace', 'Mod+Delete', 'Alt+Backspace', 'Alt+Delete'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Keys = Record.ReadonlyRecord<string, AppHotkeyInput>;

const Platforms = Schema.Struct({ default: Schema.NullOr(ShortcutRecording.Value), ...Struct.Record(HOTKEY_PLATFORMS, Schema.optionalKey(Schema.NullOr(ShortcutRecording.Value))) });

const Binding = Schema.Union([ShortcutRecording.Value, Schema.Struct({ ...Platforms.fields, alternates: Schema.optionalKey(Schema.Array(Schema.Union([ShortcutRecording.Value, Platforms]))) })]);

type HeldKeys = Record.ReadonlyRecord<string, { readonly hotkey: AppHotkeyBinding | ResolvableModifier; readonly scope?: string }>;

interface Options {
    readonly target?: Document | HTMLElement;
    readonly whileModal?: boolean;
    readonly accepts?: (id: string) => boolean;
    readonly act?: (id: string) => void;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const overlaps = (left: AppHotkeyBinding, right: AppHotkeyBinding, platform = detectPlatform()): boolean => {
    const alternatives = resolveHotkeys(right, platform);
    return resolveHotkeys(left, platform).some((hotkey) => alternatives.some((other) => areHotkeysEqual(hotkey, other, platform)));
};

const editsText = (hotkey: AppHotkeyBinding): boolean => resolveHotkeys(hotkey).some((resolved) => editingShortcuts.some((edit) => areHotkeysEqual(resolved, edit)));

const accepts = (options: Options, id: string) => options.accepts?.(id) ?? (options.whileModal === true || options.target instanceof HTMLElement || getHotkeyManager().scopes.state.exclusive !== null || isForeground(document.body));

const bindKeys = (initialKeys: Keys, options: Options, run: (id: string, event: KeyboardEvent, context: HotkeyCallbackContext) => void): { readonly update: (keys: Keys) => void; readonly close: () => void } => {
    const { appHotkeys } = getHotkeyManager();
    const { target } = options;
    const latestKeys = MutableRef.make(defineAppHotkeys<Keys>(initialKeys));
    const acceptedIds = MutableRef.make(HashSet.empty<string>());
    const accept = (id: string) => {
        const isAccepted = accepts(options, id);
        MutableRef.update(acceptedIds, isAccepted ? HashSet.add(id) : HashSet.remove(id));
        return isAccepted;
    };
    const { update, destroy } = createHotkeyBindings();
    const sync = () => {
        update(
            Record.values(MutableRef.get(latestKeys)).flatMap((key) => {
                const app = resolveAppHotkey(key, appHotkeys.state);
                const { id } = app;
                const { requireReset = true, preventDefault = true, stopPropagation = true, eventType } = app.options ?? {};
                const isChord = eventType !== 'keyup' && !resolveHotkeys(app.hotkey).some(isHotkeySequence);
                const fire = (event: KeyboardEvent, context: HotkeyCallbackContext) => {
                    options.act?.(id);
                    run(id, event, context);
                };
                const callback = (event: KeyboardEvent, context: HotkeyCallbackContext) => {
                    const isTaken = event.repeat ? HashSet.has(MutableRef.get(acceptedIds), id) : accept(id);
                    const cancels = isTaken ? preventDefault !== false : preventDefault === 'always';
                    (cancels ? event : undefined)?.preventDefault();
                    (isTaken && stopPropagation ? event : undefined)?.stopPropagation();
                    (isTaken && !(requireReset && event.repeat) ? fire : undefined)?.(event, context);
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
            MutableRef.set(latestKeys, defineAppHotkeys<Keys>(keys));
            sync();
        },
        close: () => {
            unfollow();
            destroy();
        },
    };
};

const isModifier = (hotkey: AppHotkeyBinding | ResolvableModifier): hotkey is ResolvableModifier => Predicate.isString(hotkey) && isModifierKey(hotkey);

const bindHeldKeys = (rows: HeldKeys, options: Options, emit: (change: { readonly id: string; readonly isHeld: boolean }) => void): (() => void) => {
    const { store } = getKeyStateTracker();
    const previous = MutableRef.make(store.state);
    const down = MutableRef.make<Record.ReadonlyRecord<string, Predicate.Predicate<KeyStateTrackerState>>>({});
    const change = (next: typeof down.current) => {
        const last = MutableRef.getAndSet(down, next);
        const released = Record.keys(last).filter((id) => !Record.has(next, id));
        const pressed = Record.keys(next).filter((id) => !Record.has(last, id));
        released.forEach((id) => emit({ id, isHeld: false }));
        pressed.forEach((id) => emit({ id, isHeld: true }));
    };
    const [chords, alone] = Record.partition(rows, ({ hotkey, ...row }) => (isModifier(hotkey) ? Result.fail({ ...row, name: resolveModifier(hotkey) }) : Result.succeed({ ...row, hotkey })));
    const { close } = bindKeys(chords, options, (id, { code, key }, context) => {
        const modifiers = (context.kind === 'chord' ? context.parsedChord : context.parsedSequence.at(-1))?.modifiers ?? [];
        const held = ({ heldKeys, heldCodes }: KeyStateTrackerState) => modifiers.every((name) => heldKeys.includes(name)) && (code === '' ? heldKeys.includes(normalizeKeyName(key)) : Record.values(heldCodes).includes(code));
        change({ ...MutableRef.get(down), [id]: held });
    });
    const subscription = store.subscribe((state) => {
        const last = MutableRef.getAndSet(previous, state);
        const held = Record.filter(MutableRef.get(down), (isHeld) => isHeld(state));
        const pressed = Record.filter(alone, ({ name, scope }, id) => state.heldKeys.length === 1 && state.heldKeys.includes(name) && !last.heldKeys.includes(name) && getHotkeyManager().isScopeActive(scope) && accepts(options, id));
        Record.keys(pressed).forEach((id) => options.act?.(id));
        change({
            ...held,
            ...Record.map(
                pressed,
                ({ name }) =>
                    (next: KeyStateTrackerState) =>
                        next.heldKeys.includes(name),
            ),
        });
    });
    return () => {
        subscription.unsubscribe();
        close();
    };
};

const listen = <const Rows extends Keys>(keys: Rows, options: Options = {}, changes: Stream.Stream<Keys> = Stream.empty): Effect.Effect<Stream.Stream<{ readonly id: keyof Rows & string; readonly repeat: boolean }>, never, Scope.Scope> =>
    SynchronousStream.listen<{ readonly id: string; readonly repeat: boolean }>((emit) =>
        Effect.acquireRelease(
            Effect.sync(() => bindKeys(keys, options, (id, { repeat }) => emit({ id, repeat }))),
            ({ close }) => Effect.sync(close),
        ).pipe(
            Effect.flatMap(({ update }) =>
                Effect.forkScoped(
                    Stream.runForEach(changes, (nextKeys) => Effect.sync(() => update(nextKeys))),
                    { startImmediately: true },
                ),
            ),
        ),
    );

const subscribe = <Rows extends Record.ReadonlyRecord<string, object>, Change, Message>(name: string, rows: Rows, toMessage: (change: Change) => Message, options: Options, bind: (emit: (change: Change) => void) => () => void): Subscription.Subscription<Message> =>
    Subscription.direct<(change: Change) => Message, Message>(name, [Formatter.formatJson(rows), options.whileModal ?? false], toMessage, (_context, { emit, enter }) => bind((change) => enter((toLatestMessage) => emit(toLatestMessage(change)))));

const Shortcuts = Object.assign(<const Rows extends Keys, Message>(keys: Rows, toMessage: (id: keyof Rows & string) => Message, options: Options = {}): Subscription.Subscription<Message> => subscribe<Rows, string, Message>('Shortcuts', keys, toMessage, options, (emit) => bindKeys(keys, options, emit).close), {
    Binding,
    overlaps,
    editsText,
    listen,
    stream: <const Rows extends Keys>(keys: Rows, options?: Options, changes?: Stream.Stream<Keys>) => SynchronousStream.unwrap(listen(keys, options, changes)),
    hold: <const Rows extends HeldKeys, Message>(rows: Rows, toMessage: (change: { readonly id: keyof Rows & string; readonly isHeld: boolean }) => Message, options: Options = {}): Subscription.Subscription<Message> =>
        subscribe<Rows, { readonly id: string; readonly isHeld: boolean }, Message>('Shortcuts.hold', rows, toMessage, options, (emit) => bindHeldKeys(rows, options, emit)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shortcuts };
