import type { OpenTui } from '@effect/ui-opentui';
import type { Keymap, KeymapEvent, KeySequencePart } from '@opentui/keymap';
import { registerBackspacePopsPendingSequence, registerEmacsBindings, registerEscapeClearsPendingSequence, registerModBindings, registerNeovimDisambiguation, registerTimedLeader, type TimedLeaderOptions } from '@opentui/keymap/addons';
import { type BindingConfig, createBindingLookup, formatCommandBindings, formatKeySequence } from '@opentui/keymap/extras';
import { getGraphSnapshot } from '@opentui/keymap/extras/graph';
import { Array, Chunk, Context, Effect, Formatter, HashMap, Layer, Option, Order, pipe, Predicate, Queue, Record, Schema, Stream, Struct } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Subscription, UiAtom } from 'effect/ui';
import { ListNavigation } from 'effect/ui/kit';

// --- [VALUES] --------------------------------------------------------------------------

const ACTIONS = { dismiss: 'escape', accept: 'return', next: 'tab', previous: 'shift+tab', up: ['up', 'k'], down: ['down', 'j'], left: ['left', 'h'], right: ['right', 'l'], first: ['home', 'gg'], last: ['end', 'shift+g'], pageUp: 'pageup', pageDown: 'pagedown', toggle: 'space' } as const satisfies BindingConfig;

const DIRECTIONS = { next: 1, previous: -1, up: -1, down: 1, left: -1, right: 1 } as const satisfies { readonly [Name in keyof typeof ACTIONS]?: 1 | -1 };

const PRIORITIES = ['fallback', 'default', 'override'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Command = Schema.Struct({ id: Schema.String, title: Schema.String, ...Struct.Record(['description', 'group', 'keys'], Schema.optional(Schema.String)), keywords: Schema.optional(Schema.Array(Schema.String)), ...Struct.Record(['enabled', 'checked', 'recorded', 'searchable', 'reachable'], Schema.Boolean) });

const Hints = Schema.Struct({ active: Schema.Array(Schema.Struct({ keys: Schema.String, title: Schema.String, continues: Schema.Boolean })), pending: Schema.String });

interface Shortcut {
    readonly on: keyof typeof ACTIONS | { readonly key: string };
    readonly title?: string | undefined;
    readonly enabled?: boolean | undefined;
}

interface Registration {
    readonly scope?: number | undefined;
    readonly priority?: (typeof PRIORITIES)[number] | undefined;
    readonly shortcuts?: readonly (Shortcut & { readonly run: () => boolean })[] | undefined;
    readonly commands?: readonly (Omit<typeof Command.Type, 'keys' | 'reachable'> & { readonly shortcuts: readonly string[]; readonly run: () => boolean })[] | undefined;
}

declare module 'effect/ui/Command' {
    interface FrameworkServices {
        readonly Keymap: TuiKeymap;
    }
}

const engine = Atom.make<{ readonly hints: () => (typeof Hints)['Type']; readonly commands: () => readonly (typeof Command.Type)[] }>({ hints: () => ({ active: [], pending: '' }), commands: Array.empty }).pipe(Atom.keepAlive);

const recent = Atom.make<readonly string[]>([]).pipe(Atom.keepAlive);

const make = Effect.fnUntraced(function* <T extends object, E extends KeymapEvent>({ keymap, bindings = {}, leader }: { readonly keymap: Keymap<T, E>; readonly bindings?: BindingConfig | undefined; readonly leader?: TimedLeaderOptions | undefined }) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const lookup = createBindingLookup<T, E>({ ...ACTIONS, ...bindings });
    const display = { tokenDisplay: (_: string, { stroke }: Pick<KeySequencePart, 'stroke'>) => keymap.formatKey(stroke) };
    const keysOf = (on: Shortcut['on']) => (Predicate.isString(on) ? lookup.get(on) : [on]);
    const reachable = (scope: unknown): boolean => Predicate.isNumber(scope) && scope >= registry.get(TuiKeymap.floor);
    const readHints = () => {
        const { activeKeys, bindings: bound, pendingSequence } = getGraphSnapshot(keymap, { includeTargets: false });
        const depth = pendingSequence.length;
        const titles = bound.reduce((index, { reachable: runs, sequence, attrs }) => {
            const stroke = sequence[depth]?.stroke;
            const title = attrs?.['title'];
            return runs && stroke !== undefined && Predicate.isString(title) && pendingSequence.every(({ match }, at) => sequence[at]?.match === match) ? HashMap.modifyAt(index, [stroke, sequence.length > depth + 1], (prior) => prior.pipe(Option.getOrElse(Chunk.empty), Chunk.append(title), Option.some)) : index;
        }, HashMap.empty<readonly [stroke: (typeof activeKeys)[number]['stroke'], continues: boolean], Chunk.Chunk<string>>());
        return {
            active: activeKeys.flatMap(({ continues, ...key }) =>
                titles.pipe(
                    HashMap.get([key.stroke, continues]),
                    Option.map((group) => ({ keys: formatKeySequence([key], display), title: Array.dedupe(group).join('/'), continues })),
                    Option.toArray,
                ),
            ),
            pending: formatKeySequence(pendingSequence, display),
        };
    };
    const readCommands = () =>
        pipe(
            keymap.getCommandEntries({ visibility: 'registered' }),
            Array.flatMap(({ command, bindings: held }) => Option.toArray(decodeCommand({ ...command, id: command.name, reachable: reachable(command['scope']), keys: formatCommandBindings(held, display) }))),
            Array.sortWith((command) => !command.reachable, Order.Boolean),
            Array.dedupeWith((held, other) => held.id === other.id),
        );
    const publish = () => {
        registry.set(engine, { hints: readHints, commands: readCommands });
    };
    const space = new Set(Array.map(keymap.parseKeySequence(' '), ({ stroke }) => stroke.name));
    yield* Effect.acquireRelease(
        Effect.sync(() => [
            ...Array.fromNullishOr(leader).map((options) => registerTimedLeader(keymap, options)),
            registerEmacsBindings(keymap),
            registerModBindings(keymap),
            registerNeovimDisambiguation(keymap),
            registerEscapeClearsPendingSequence(keymap),
            registerBackspacePopsPendingSequence(keymap),
            keymap.registerLayerFields({ scope: (value, context) => context.activeWhen({ get: () => reachable(value), subscribe: (onChange) => registry.subscribe(TuiKeymap.floor, onChange) }) }),
            keymap.registerBindingFields({ title: (value, context) => context.attr('title', value), printable: (_, context) => context.activeWhen({ get: () => !registry.get(TuiKeymap.typing), subscribe: (onChange) => registry.subscribe(TuiKeymap.typing, onChange) }) }),
            keymap.appendBindingTransformer((binding, context) =>
                Array.filter([binding], ({ sequence }) => sequence.every(({ stroke }) => !stroke.ctrl && !stroke.meta && !stroke.super && ([...stroke.name].length === 1 || space.has(stroke.name)))).forEach((held) => {
                    context.skipOriginal();
                    context.add({ ...held, printable: true });
                }),
            ),
            keymap.intercept('key:after', ({ handled, focused, consume }) => (handled || focused !== null || registry.get(TuiKeymap.typing) || reachable(0) ? undefined : consume({ preventDefault: true, stopPropagation: true }))),
            keymap.on('state', publish),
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
    publish();
    return {
        register: ({ scope = 0, priority = 'default', shortcuts = [], commands = [] }: Registration) =>
            keymap.registerLayer({
                scope,
                priority: (Number.isFinite(scope) ? scope : 0) * PRIORITIES.length + PRIORITIES.indexOf(priority),
                commands: commands.map(({ id, shortcuts: _, run, ...command }) => ({
                    ...command,
                    name: id,
                    scope,
                    run: () => {
                        registry.update(recent, (held) => (command.recorded ? Array.dedupe([id, ...held]) : held));
                        return !command.enabled || run();
                    },
                })),
                bindings: [
                    ...shortcuts.filter(({ enabled }) => enabled !== false).flatMap(({ on, title, run }) => keysOf(on).map((binding) => ({ ...binding, title, cmd: run }))),
                    ...commands.flatMap(({ id, title, enabled, shortcuts: keys }) => (Record.has(bindings, id) ? lookup.get(id) : keys.map((key) => ({ key }))).map((binding) => ({ ...binding, title: enabled ? title : undefined, cmd: id }))),
                ],
            }),
        format: (on: Shortcut['on']) =>
            formatCommandBindings(
                keysOf(on).map(({ key }) => ({ sequence: keymap.parseKeySequence(key) })),
                display,
            ),
        run: (id: (typeof Command.Type)['id']): boolean => registry.get(TuiKeymap.commands).some((command) => command.id === id && command.enabled && command.reachable) && keymap.dispatchCommand(id).ok,
    };
});

class TuiKeymap extends Context.Service<TuiKeymap>()('@rasm/tui/keymap/TuiKeymap', { make }) {
    static readonly layer = <T extends object, E extends KeymapEvent>(options: Parameters<typeof make<T, E>>[0]) => Layer.effect(TuiKeymap, make(options));

    static readonly Scope = Context.Reference<number>('@rasm/tui/Keymap/Scope', { defaultValue: () => 0 });

    static readonly floor = Atom.make(0).pipe(Atom.keepAlive);

    static readonly typing = Atom.make(false).pipe(Atom.keepAlive);

    static readonly keyboard = Atom.make<((key: OpenTui.KeyPayload) => boolean) | undefined>(undefined).pipe(Atom.keepAlive);

    static readonly commands = Atom.make((get) => {
        const order = get(recent);
        return Array.sortWith(get(engine).commands(), ({ id }) => (order.includes(id) ? order.indexOf(id) : order.length), Order.Number);
    });

    static readonly hints = Atom.make((get) => get(engine).hints());

    static readonly shared = { hints: UiAtom.share(TuiKeymap.hints, { name: 'Hints', schema: Hints }), commands: UiAtom.share(TuiKeymap.commands, { name: 'Commands', schema: Schema.Array(Command) }), keyboard: UiAtom.share(TuiKeymap.keyboard, { name: 'Keyboard' }) };

    static readonly attach = <Bound extends Record.ReadonlyRecord<string, { readonly message: unknown }>>(name: string, bound: Bound, registration: (run: (key: string) => () => boolean) => Omit<Registration, 'scope'>): Subscription.Subscription<Bound[string]['message'], TuiKeymap> =>
        Subscription.direct(name, Formatter.format(Record.map(bound, Struct.omit(['message']))), bound, (context, { drawn, emit, enter }) =>
            Context.get(context, TuiKeymap).register({
                scope: Context.get(context, TuiKeymap.Scope),
                ...registration((key) => () => {
                    const shown = drawn();
                    enter((latest) => Array.fromNullishOr(latest[key]).forEach(({ message }) => (shown ? emit(message) : undefined)));
                    return shown;
                }),
            }),
        );

    static readonly subscribe = <const Shortcuts extends readonly (Shortcut & { readonly message: unknown })[]>(shortcuts: Shortcuts, priority: (typeof PRIORITIES)[number] = 'default'): Subscription.Subscription<Shortcuts[number]['message'], TuiKeymap> =>
        TuiKeymap.attach(`@rasm/tui/Keymap/${priority}`, Record.fromEntries(shortcuts.map((shortcut: Shortcuts[number], index) => [String(index), shortcut])), (run) => ({ priority, shortcuts: shortcuts.map((shortcut, index) => ({ ...shortcut, run: run(String(index)) })) }));

    static readonly traverse = <A, Msg>(
        order: Array.NonEmptyReadonlyArray<A>,
        current: A,
        { to, title, along = ['next', 'previous'], loop = 'wrap' }: { readonly to: (target: A) => Msg; readonly title?: ((target: A) => string | undefined) | undefined; readonly along?: readonly (keyof typeof DIRECTIONS)[] | undefined; readonly loop?: Exclude<ListNavigation.Loop, 'escape'> | undefined },
    ): readonly { readonly on: keyof typeof DIRECTIONS; readonly message: Msg; readonly title: string | undefined }[] =>
        along.map((on) => {
            const target = Array.getUnsafe(order, ListNavigation.step(order.indexOf(current), order.length - 1, DIRECTIONS[on], loop));
            return { on, message: to(target), title: title?.(target) };
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCommand = Schema.decodeUnknownOption(Command);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiKeymap };
