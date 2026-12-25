import type { OpenTui } from '@effect/ui-opentui';
import type { Keymap, KeymapEvent, KeySequencePart } from '@opentui/keymap';
import { registerBackspacePopsPendingSequence, registerEmacsBindings, registerEscapeClearsPendingSequence, registerModBindings, registerNeovimDisambiguation, registerTimedLeader, type TimedLeaderOptions } from '@opentui/keymap/addons';
import { type BindingConfig, type BindingValue, createBindingLookup, type FormatKeySequenceOptions, formatKeySequence } from '@opentui/keymap/extras';
import { getGraphSnapshot } from '@opentui/keymap/extras/graph';
import { Array, Context, Effect, Formatter, Function, Number, Option, Order, pipe, Predicate, Queue, Record, Schema, Stream, Struct } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Subscription } from 'effect/ui';

// --- [VALUES] --------------------------------------------------------------------------

const ACTIONS = {
    dismiss: 'escape',
    accept: ['return', 'kpenter'],
    next: 'tab',
    previous: 'shift+tab',
    up: ['up', 'k'],
    down: ['down', 'j'],
    left: ['left', 'h'],
    right: ['right', 'l'],
    first: ['home', 'gg', 'ctrl+home'],
    last: ['end', 'shift+g', 'ctrl+end'],
    pageUp: 'pageup',
    pageDown: 'pagedown',
    toggle: ['space', 'ctrl+t'],
    copy: ['y', 'ctrl+y'],
} as const satisfies BindingConfig;

const TITLES: { readonly [Name in keyof typeof ACTIONS]?: string | undefined } = { dismiss: 'Close', accept: 'Accept', next: 'Next', previous: 'Previous', up: 'Up', down: 'Down', left: 'Left', right: 'Right', first: 'First', last: 'Last', pageUp: 'Page up', pageDown: 'Page down', toggle: 'Mark', copy: 'Copy' };

const EDITOR_KEYS = new Set(['backspace', 'delete', 'end', 'home', 'left', 'right', 'space']);

const ORDER = Struct.keys(ACTIONS);

const PRIORITIES = ['fallback', 'default', 'override'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Command = Schema.Struct({
    id: Schema.String,
    title: Schema.String,
    ...Struct.Record(['description', 'group'], Schema.optional(Schema.String)),
    keys: Schema.Array(Schema.String),
    keywords: Schema.optional(Schema.Array(Schema.String)),
    ...Struct.Record(['enabled', 'checked', 'recorded', 'searchable', 'reachable'], Schema.Boolean),
});

const Hints = Schema.Struct({ active: Schema.Array(Schema.Struct({ keys: Schema.Array(Schema.String), title: Schema.String, continues: Schema.Boolean })), pending: Schema.Array(Schema.String) });

const DrawnPredicate = Schema.declare((value): value is () => boolean => Predicate.isFunction(value));

const Title = Schema.Struct({ text: Schema.String, rank: Schema.Int, isDrawn: DrawnPredicate });

type Shortcut = { readonly on: keyof typeof ACTIONS | { readonly key: string } } & Partial<{ readonly title: string | undefined; readonly enabled: boolean | undefined }>;

type Registration = Partial<{
    readonly scope: number | undefined;
    readonly priority: (typeof PRIORITIES)[number] | undefined;
    readonly isDrawn: (() => boolean) | undefined;
    readonly shortcuts: readonly (Shortcut & { readonly run: () => boolean })[] | undefined;
    readonly commands: readonly (Omit<typeof Command.Type, 'keys' | 'reachable'> & { readonly shortcuts: readonly (string | { readonly action: keyof typeof ACTIONS })[]; readonly run: () => boolean })[] | undefined;
}>;

const keymapState = Atom.make<{ readonly hints: () => (typeof Hints)['Type']; readonly commands: () => readonly (typeof Command.Type)[] }>({ hints: () => ({ active: [], pending: [] }), commands: Array.empty }).pipe(Atom.keepAlive);

const recent = Atom.make<readonly string[]>([]).pipe(Atom.keepAlive);

const make = Effect.fnUntraced(function* <T extends object, E extends KeymapEvent>({
    keymap,
    bindings = {},
    titles,
    keyNames = { modifierAliases: { meta: 'alt' }, keyNameAliases: { kpenter: 'enter' } },
    leader,
}: {
    readonly keymap: Keymap<T, E>;
    readonly bindings?: (Partial<Record.ReadonlyRecord<keyof typeof ACTIONS, BindingValue>> & Record.ReadonlyRecord<`${string}/${string}`, BindingValue>) | undefined;
    readonly titles?: typeof TITLES | undefined;
    readonly keyNames?: Pick<FormatKeySequenceOptions, 'keyNameAliases' | 'modifierAliases' | 'separator'> | undefined;
    readonly leader?: TimedLeaderOptions | undefined;
}) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const lookup = createBindingLookup<T, E>({ ...ACTIONS, ...bindings });
    const actionTitles: typeof TITLES = { ...TITLES, ...titles };
    const format = (sequence: readonly KeySequencePart[]) => formatKeySequence(sequence, { ...keyNames, tokenDisplay: (_, { stroke, display }) => formatKeySequence([{ stroke, display }], keyNames) });
    const strokeOrder = new Map<string, number>();
    const keysOf = (on: Shortcut['on']) => (Predicate.isString(on) ? lookup.get(on) : [on]);
    const reachable = (scope: unknown): boolean => Predicate.isNumber(scope) && scope >= registry.get(minimumScope);
    const readHints = () => {
        const { activeKeys, bindings: activeBindings, pendingSequence } = getGraphSnapshot(keymap, { includeTargets: false });
        const depth = pendingSequence.length;
        const titlesByStroke = Array.groupBy(
            activeBindings.flatMap(({ reachable: runs, sequence, attrs }) =>
                Option.toArray(decodeTitle(attrs?.['title'])).flatMap((title) =>
                    runs && title.isDrawn() && pendingSequence.every(({ match }, index) => sequence[index]?.match === match) ? Array.fromNullishOr(sequence[depth]).map(({ stroke }) => ({ ...title, stroke: keymap.formatKey(stroke), continues: sequence.length > depth + 1 })) : [],
                ),
            ),
            ({ stroke, continues }) => `${stroke} ${continues}`,
        );
        const hints = activeKeys.flatMap((key) =>
            Option.toArray(Record.get(titlesByStroke, `${keymap.formatKey(key.stroke)} ${key.continues}`)).map((group) => ({
                key: formatKeySequence([key], keyNames),
                title: Array.dedupe(group.map(({ text }) => text)).join('/'),
                rank: Number.ReducerMin.combineAll(group.map(({ rank }) => rank)),
                order: strokeOrder.getOrInsertComputed(keymap.formatKey(key.stroke), () => strokeOrder.size),
                continues: key.continues,
            })),
        );
        return {
            active: Record.values(Array.groupBy(Array.sort(hints, Order.Struct({ rank: Order.Number, order: Order.Number })), ({ title, continues }) => `${title} ${continues}`)).map((alternates) => ({
                ...Struct.pick(Array.headNonEmpty(alternates), ['title', 'continues']),
                keys: Array.dedupe(alternates.map(({ key }) => key)),
            })),
            pending: pendingSequence.map((part) => format([part])),
        };
    };
    const readCommands = () =>
        pipe(
            keymap.getCommandEntries({ visibility: 'registered' }),
            Array.flatMap(({ command, bindings: commandBindings }) => Option.toArray(decodeCommand({ ...command, id: command.name, reachable: reachable(command['scope']) && isDrawnPredicate(command['isDrawn']) && command['isDrawn'](), keys: Array.dedupe(commandBindings.map(({ sequence }) => format(sequence))) }))),
            Array.sortWith((command) => !command.reachable, Order.Boolean),
            Array.dedupeWith((left, right) => left.id === right.id),
        );
    const publish = () => {
        registry.set(keymapState, { hints: readHints, commands: readCommands });
    };
    const changes = yield* Queue.sliding<void>(1);
    const announce = () => {
        publish();
        Queue.offerUnsafe(changes, undefined);
    };
    yield* Effect.acquireRelease(
        Effect.sync(() => [
            ...Array.fromNullishOr(leader).map((options) => registerTimedLeader(keymap, options)),
            registerEmacsBindings(keymap),
            registerModBindings(keymap),
            registerNeovimDisambiguation(keymap),
            registerEscapeClearsPendingSequence(keymap),
            registerBackspacePopsPendingSequence(keymap),
            keymap.registerLayerFields({ scope: (value, context) => context.activeWhen({ get: () => reachable(value), subscribe: (onChange) => registry.subscribe(minimumScope, onChange) }) }),
            keymap.registerBindingFields({ title: (value, context) => context.attr('title', value), typed: (_, context) => context.activeWhen({ get: () => !registry.get(isTyping), subscribe: (onChange) => registry.subscribe(isTyping, onChange) }) }),
            keymap.appendBindingTransformer((binding, context) =>
                Array.filter([binding], ({ sequence }) => sequence.every(({ stroke }) => !stroke.ctrl && !stroke.meta && !stroke.super && ([...stroke.name].length === 1 || EDITOR_KEYS.has(stroke.name)))).forEach((parsed) => {
                    context.skipOriginal();
                    context.add({ ...parsed, typed: true });
                }),
            ),
            keymap.intercept('key:after', ({ handled, focused, consume }) => (handled || focused !== null || registry.get(isTyping) || reachable(0) ? undefined : consume({ preventDefault: true, stopPropagation: true }))),
            keymap.on('state', announce),
            keymap.on('pendingSequence', publish),
        ]),
        (detach) => Effect.forEach(detach, (off) => Effect.sync(off), { discard: true }),
    );
    yield* Stream.callback<string>((queue) => {
        const report = ({ message }: { readonly message: string }) => {
            Queue.offerUnsafe(queue, message);
        };
        return Effect.acquireRelease(
            Effect.sync(() => [keymap.on('warning', report), keymap.on('error', report)]),
            (detach) => Effect.forEach(detach, (off) => Effect.sync(off), { discard: true }),
        );
    }).pipe(
        Stream.runForEach((message) => Effect.logWarning(message)),
        Effect.forkScoped({ startImmediately: true }),
    );
    yield* Stream.fromQueue(changes).pipe(
        Stream.runForEach(() => Effect.sync(publish)),
        Effect.forkScoped({ startImmediately: true }),
    );
    publish();
    return {
        register: ({ scope = 0, priority = 'default', isDrawn = Function.constTrue, shortcuts = [], commands: commandRows = [] }: Registration) =>
            keymap.registerLayer({
                scope,
                priority: (globalThis.Number.isFinite(scope) ? scope : 0) * PRIORITIES.length + PRIORITIES.indexOf(priority),
                commands: commandRows.map(({ id, shortcuts: _, run, ...command }) => ({
                    ...command,
                    name: id,
                    scope,
                    isDrawn,
                    run: () => {
                        registry.update(recent, (ids) => (command.recorded && command.enabled ? Array.dedupe([id, ...ids]) : ids));
                        return !command.enabled || run();
                    },
                })),
                bindings: [
                    ...shortcuts
                        .filter(({ enabled }) => enabled !== false)
                        .flatMap(({ on, title, run }) => {
                            const text = title ?? (Predicate.isString(on) ? actionTitles[on] : undefined);
                            const rank = title === undefined && Predicate.isString(on) ? 1 + ORDER.indexOf(on) : 0;
                            return keysOf(on).map((binding) => ({ ...binding, title: { text, rank, isDrawn }, cmd: run }));
                        }),
                    ...commandRows.flatMap(({ id, title, enabled, shortcuts: keys }) =>
                        (Predicate.hasProperty(bindings, id) ? lookup.get(id) : keys.flatMap((on) => (Predicate.isString(on) ? [{ key: on }] : lookup.get(on.action)))).map((binding) => ({ ...binding, title: { text: enabled ? title : undefined, rank: 0, isDrawn }, cmd: id })),
                    ),
                ],
            }),
        keys: (on: Shortcut['on']) => Array.dedupe(keysOf(on).map(({ key }) => format(keymap.parseKeySequence(key)))),
        run: (id: (typeof Command.Type)['id']): boolean => readCommands().some((command) => command.id === id && command.enabled && command.reachable) && keymap.dispatchCommand(id).ok,
    };
});

const minimumScope = Atom.make(0).pipe(Atom.keepAlive);

const isTyping = Atom.make(false).pipe(Atom.keepAlive);

const Scope = Context.Reference<number>('@rasm/tui/keyboard/Scope', { defaultValue: () => 0 });

const commands = Atom.make((get) => {
    const order = get(recent);
    return Array.sortWith(get(keymapState).commands(), ({ id }) => (order.includes(id) ? order.indexOf(id) : order.length), Order.Number);
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCommand = Schema.decodeUnknownOption(Command);

const decodeTitle = Schema.decodeUnknownOption(Title);

const isDrawnPredicate = Schema.is(DrawnPredicate);

const Keyboard = {
    make,
    Command,
    Hints,
    Scope,
    minimumScope,
    isTyping,
    commands,
    hints: Atom.make((get) => get(keymapState).hints()),
    press: Atom.make<((key: OpenTui.KeyPayload) => boolean) | undefined>(undefined).pipe(Atom.keepAlive),
    attach: <Service, Bound extends Record.ReadonlyRecord<string, { readonly message: unknown }>>(
        service: Context.Key<Service, Pick<Effect.Success<ReturnType<typeof make>>, 'register'>>,
        name: string,
        bound: Bound,
        registration: (run: (key: string) => () => boolean) => Omit<Registration, 'scope'>,
    ): Subscription.Subscription<Bound[string]['message'], Service> =>
        Subscription.direct(name, Formatter.format(Record.map(bound, Struct.omit(['message']))), bound, (context, { drawn, emit, enter }) =>
            Context.get(context, service).register({
                scope: Context.get(context, Scope),
                isDrawn: drawn,
                ...registration((key) => () => {
                    const isShown = drawn();
                    enter((latest) => Array.fromNullishOr(latest[key]).forEach(({ message }) => (isShown ? emit(message) : undefined)));
                    return isShown;
                }),
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Keyboard };
