import type { Keymap, KeymapEvent, KeySequencePart, ReactiveMatcher } from '@opentui/keymap';
import { registerBackspacePopsPendingSequence, registerEmacsBindings, registerEnabledFields, registerEscapeClearsPendingSequence, registerModBindings, registerNeovimDisambiguation, registerTimedLeader, type TimedLeaderOptions } from '@opentui/keymap/addons';
import { type BindingConfig, createBindingLookup, formatCommandBindings, formatKeySequence } from '@opentui/keymap/extras';
import { getGraphSnapshot } from '@opentui/keymap/extras/graph';
import { Array, Chunk, Context, Effect, Formatter, HashMap, Layer, MutableRef, Option, Order, pipe, Predicate, Queue, Record, Schema, Stream, Struct } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Subscription, UiAtom } from 'effect/ui';
import { ListNavigation } from 'effect/ui/kit';

// --- [VALUES] --------------------------------------------------------------------------

const ACTIONS = { dismiss: 'escape', accept: 'return', next: 'tab', previous: 'shift+tab', up: ['up', 'k'], down: ['down', 'j'], left: ['left', 'h'], right: ['right', 'l'], first: ['home', 'gg'], last: ['end', 'shift+g'], pageUp: 'pageup', pageDown: 'pagedown', toggle: 'space' } as const satisfies BindingConfig;

const DIRECTIONS = { next: 1, previous: -1, up: -1, down: 1, left: -1, right: 1 } as const satisfies { readonly [Name in keyof typeof ACTIONS]?: 1 | -1 };

const PRIORITIES = ['fallback', 'default', 'override'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Shortcut {
    readonly on?: keyof typeof ACTIONS | { readonly key: string } | undefined;
    readonly title?: string | undefined;
    readonly id?: string | undefined;
    readonly group?: string | undefined;
    readonly enabled?: boolean | undefined;
}

const Command = Schema.Struct({ id: Schema.String, title: Schema.String, group: Schema.optional(Schema.String), keys: Schema.optional(Schema.String), enabled: Schema.Boolean });

const Hints = Schema.Struct({ active: Schema.Array(Schema.Struct({ keys: Schema.String, title: Schema.String, continues: Schema.Boolean })), pending: Schema.String });

declare module 'effect/ui/Command' {
    interface FrameworkServices {
        readonly Keymap: TuiKeymap;
    }
}

const make = Effect.fnUntraced(function* <T extends object, E extends KeymapEvent>({ keymap, typing, bindings = {}, leader }: { readonly keymap: Keymap<T, E>; readonly typing: ReactiveMatcher; readonly bindings?: BindingConfig | undefined; readonly leader?: TimedLeaderOptions | undefined }) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const lookup = createBindingLookup<T, E>({ ...ACTIONS, ...bindings });
    const display = { tokenDisplay: (_: string, { stroke }: Pick<KeySequencePart, 'stroke'>) => keymap.formatKey(stroke) };
    const recent = MutableRef.make<readonly string[]>([]);
    const keysOf = ({ on, id }: Shortcut) => {
        const name = id !== undefined && Record.has(bindings, id) ? id : on;
        return Predicate.isString(name) ? lookup.get(name) : Array.fromNullishOr(name).map(({ key }) => ({ key }));
    };
    const live = (scope: unknown): boolean => Predicate.isNumber(scope) && scope >= registry.get(TuiKeymap.floor);
    const publish = () => {
        const { activeKeys, bindings: bound, pendingSequence } = getGraphSnapshot(keymap, { includeTargets: false });
        const depth = pendingSequence.length;
        const titles = bound.reduce((index, { reachable, sequence, attrs }) => {
            const stroke = sequence[depth]?.stroke;
            const title = attrs?.['title'];
            return reachable && stroke !== undefined && Predicate.isString(title) && pendingSequence.every(({ match }, at) => sequence[at]?.match === match) ? HashMap.modifyAt(index, [stroke, sequence.length > depth + 1], (prior) => prior.pipe(Option.getOrElse(Chunk.empty), Chunk.append(title), Option.some)) : index;
        }, HashMap.empty<readonly [stroke: (typeof activeKeys)[number]['stroke'], continues: boolean], Chunk.Chunk<string>>());
        registry.set(TuiKeymap.hints, {
            active: activeKeys.flatMap(({ continues, ...key }) =>
                titles.pipe(
                    HashMap.get([key.stroke, continues]),
                    Option.map((group) => ({ keys: formatKeySequence([key], display), title: Array.dedupe(group).join('/'), continues })),
                    Option.toArray,
                ),
            ),
            pending: formatKeySequence(pendingSequence, display),
        });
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
            registerEnabledFields(keymap),
            keymap.registerLayerFields({ scope: (value, context) => context.activeWhen({ get: () => live(value), subscribe: (onChange) => registry.subscribe(TuiKeymap.floor, onChange) }) }),
            keymap.registerBindingFields({ title: (value, context) => context.attr('title', value), printable: (_, context) => context.activeWhen({ get: () => !typing.get(), subscribe: typing.subscribe }) }),
            keymap.appendBindingTransformer((binding, context) =>
                Array.filter([binding], ({ sequence }) => sequence.every(({ stroke }) => !stroke.ctrl && !stroke.meta && !stroke.super && ([...stroke.name].length === 1 || space.has(stroke.name)))).forEach((held) => {
                    context.skipOriginal();
                    context.add({ ...held, printable: true });
                }),
            ),
            keymap.intercept('key:after', ({ handled, focused, consume }) => (handled || focused !== null || live(0) ? undefined : consume({ preventDefault: true, stopPropagation: true }))),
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
        register: ({ scope, priority, shortcuts }: { readonly scope: number; readonly priority: (typeof PRIORITIES)[number]; readonly shortcuts: readonly (Shortcut & { readonly run: () => boolean })[] }) =>
            keymap.registerLayer({
                scope,
                priority: (Number.isFinite(scope) ? scope : 0) * PRIORITIES.length + PRIORITIES.indexOf(priority),
                commands: shortcuts.flatMap(({ id, title = id, group, enabled = true, run }) =>
                    Array.fromNullishOr(id).map((name) => ({
                        name,
                        title,
                        group,
                        enabled,
                        scope,
                        run: () => {
                            MutableRef.update(recent, (held) => Array.dedupe([name, ...held]));
                            return run();
                        },
                    })),
                ),
                bindings: shortcuts.filter(({ id, enabled }) => id !== undefined || enabled !== false).flatMap((shortcut) => keysOf(shortcut).map((binding) => ({ ...binding, title: shortcut.title, cmd: shortcut.id ?? shortcut.run }))),
            }),
        format: (on: NonNullable<Shortcut['on']>) =>
            formatCommandBindings(
                keysOf({ on }).map(({ key }) => ({ sequence: keymap.parseKeySequence(key) })),
                display,
            ),
        commands: () => {
            const runnable = new Set(keymap.getCommands({ visibility: 'reachable' }).map(({ name }) => name));
            const order = MutableRef.get(recent);
            return pipe(
                keymap.getCommandEntries({ visibility: 'registered', filter: { scope: live } }),
                Array.flatMap(({ command, bindings: held }) => Option.toArray(decodeCommand({ ...command, id: command.name, enabled: runnable.has(command.name), keys: formatCommandBindings(held, display) }))),
                Array.dedupeWith((held, other) => held.id === other.id),
                Array.sortWith(
                    ({ id }) =>
                        Option.getOrElse(
                            Array.findFirstIndex(order, (ran) => ran === id),
                            () => order.length,
                        ),
                    Order.Number,
                ),
            );
        },
        run: (id: (typeof Command.Type)['id']) => keymap.dispatchCommand(id).ok,
    };
});

class TuiKeymap extends Context.Service<TuiKeymap>()('@rasm/tui/keymap/TuiKeymap', { make }) {
    static readonly layer = <T extends object, E extends KeymapEvent>(options: Parameters<typeof make<T, E>>[0]) => Layer.effect(TuiKeymap, make(options));

    static readonly Command = Command;

    static readonly Scope = Context.Reference<number>('@rasm/tui/Keymap/Scope', { defaultValue: () => 0 });

    static readonly floor = Atom.make(0).pipe(Atom.keepAlive);

    static readonly hints = Atom.make<(typeof Hints)['Type']>({ active: [], pending: '' }).pipe(Atom.keepAlive);

    static readonly shared = UiAtom.share(TuiKeymap.hints, { name: 'Keymap', schema: Hints });

    static readonly subscribe = <const Shortcuts extends readonly (Shortcut & { readonly message: unknown })[]>(shortcuts: Shortcuts, priority: (typeof PRIORITIES)[number] = 'default'): Subscription.Subscription<Shortcuts[number]['message'], TuiKeymap> =>
        Subscription.direct('@rasm/tui/Keymap', [priority, ...shortcuts.map((shortcut) => Formatter.format(Struct.omit(shortcut, ['message'])))], shortcuts, (context, { drawn, emit, enter }) =>
            Context.get(context, TuiKeymap).register({
                scope: Context.get(context, TuiKeymap.Scope),
                priority,
                shortcuts: shortcuts.map((shortcut, index) => ({
                    ...shortcut,
                    run: () => {
                        const shown = drawn();
                        enter((latest) => Array.fromNullishOr(latest[index]).forEach(({ message }) => (shown ? emit(message) : undefined)));
                        return shown;
                    },
                })),
            }),
        );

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
