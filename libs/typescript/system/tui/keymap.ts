import type { Keymap, KeymapEvent, ReactiveMatcher } from '@opentui/keymap';
import { registerEmacsBindings, registerEnabledFields, registerEscapeClearsPendingSequence, registerMetadataFields, registerModBindings } from '@opentui/keymap/addons';
import { Array, Context, Effect, Equal, Function, Layer, Option, Predicate, Schema } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Subscription, UiAtom } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Action = keyof typeof ACTIONS;

type Step = { readonly [K in Action]: (typeof ACTIONS)[K]['step'] extends 0 ? never : K }[Action];

type On = Action | { readonly chord: string };

type Row =
    | { readonly on: On; readonly message: unknown; readonly desc?: string | undefined; readonly id?: undefined; readonly category?: undefined; readonly enabled?: undefined }
    | { readonly on?: On | undefined; readonly message: unknown; readonly desc: string; readonly id: string; readonly category?: string | undefined; readonly enabled?: boolean | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACTIONS = {
    dismiss: { keys: ['escape'], step: 0 },
    accept: { keys: ['return'], step: 0 },
    next: { keys: ['tab'], step: 1 },
    previous: { keys: ['shift+tab'], step: -1 },
    up: { keys: ['up'], step: -1 },
    down: { keys: ['down'], step: 1 },
    left: { keys: ['left'], step: -1 },
    right: { keys: ['right'], step: 1 },
    first: { keys: ['home'], step: 0 },
    last: { keys: ['end'], step: 0 },
    pageUp: { keys: ['pageup'], step: 0 },
    pageDown: { keys: ['pagedown'], step: 0 },
    toggle: { keys: ['space'], step: 0 },
} as const satisfies Record<string, { readonly keys: Array.NonEmptyReadonlyArray<string>; readonly step: number }>;

const PRIORITY = ['fallback', 'default', 'override'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Hints = Schema.Struct({
    active: Schema.Array(Schema.Struct({ keys: Schema.String, label: Schema.String, continues: Schema.Boolean })),
    pending: Schema.Array(Schema.String),
});

class Command extends Schema.Opaque<Command>()(Schema.Struct({ id: Schema.String, title: Schema.String, category: Schema.optionalKey(Schema.String), keys: Schema.optionalKey(Schema.String), enabled: Schema.Boolean })) {}

// --- [SERVICES] ------------------------------------------------------------------------

class KeyMap extends Context.Service<
    KeyMap,
    {
        readonly register: (layer: {
            readonly scope: Option.Option<number>;
            readonly priority: (typeof PRIORITY)[number];
            readonly rows: readonly {
                readonly keys: readonly string[];
                readonly desc?: string | undefined;
                readonly command: Option.Option<{ readonly id: Command['id']; readonly title: Command['title']; readonly category?: Command['category'] | undefined; readonly enabled?: Command['enabled'] | undefined }>;
                readonly run: () => boolean;
            }[];
        }) => () => void;
        readonly keys: (action: Action) => Array.NonEmptyReadonlyArray<string>;
        readonly display: (key: string) => string;
        readonly scopes: (layers: readonly { readonly scope: number; readonly blocks: boolean }[]) => void;
        readonly live: (scope: Option.Option<number>) => boolean;
        readonly commands: () => readonly Command[];
        readonly run: (id: Command['id']) => boolean;
    }
>()('@rasm/tui/keymap') {
    // --- [SCHEMAS]

    static readonly Scope = Context.Reference<Option.Option<number>>('@rasm/tui/KeyMap/Scope', { defaultValue: Option.none });

    static readonly Hints = Hints;

    static readonly Command = Command;

    // --- [STATE]

    static readonly hints = Atom.make<(typeof Hints)['Type']>({ active: [], pending: [] }).pipe(Atom.keepAlive);

    static readonly shared = UiAtom.share(KeyMap.hints, { name: 'KeyMap', schema: Hints });

    // --- [LAYERS]

    static readonly layer = <T extends object, E extends KeymapEvent>({ keymap, typing, actions = {} }: { readonly keymap: Keymap<T, E>; readonly typing: ReactiveMatcher; readonly actions?: Partial<Record<Action, Array.NonEmptyReadonlyArray<string>>> | undefined }) =>
        Layer.effect(
            KeyMap,
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const stack = Atom.make<readonly { readonly scope: number; readonly blocks: boolean }[]>([]).pipe(Atom.keepAlive);
                const holds = (scope: unknown) => {
                    const held = registry.get(stack);
                    return Option.match(
                        Array.findLastIndex(held, ({ blocks }) => blocks),
                        {
                            onNone: () => [Option.none<number>(), ...held.map((layer) => Option.some(layer.scope))],
                            onSome: (top) => held.slice(top).map((layer) => Option.some(layer.scope)),
                        },
                    ).some((live) => Equal.equals(live, scope));
                };
                const publish = () =>
                    registry.set(KeyMap.hints, {
                        active: keymap.getActiveKeys({ includeMetadata: true, includeBindings: true }).flatMap(({ display, continues, bindingAttrs, bindings = [] }) =>
                            Option.liftPredicate(
                                (continues ? bindings.map(({ attrs }) => attrs) : [bindingAttrs]).flatMap((attrs) => Option.toArray(Option.liftPredicate(attrs?.['desc'], Schema.is(Schema.String)))),
                                Array.isReadonlyArrayNonEmpty,
                            ).pipe(Option.match({ onNone: () => [], onSome: (labels) => [{ keys: display, label: Array.dedupe(labels).join('/'), continues }] })),
                        ),
                        pending: keymap.getPendingSequence().map(({ display }) => display),
                    });
                const space = new Set(Array.map(keymap.parseKeySequence(' '), ({ stroke }) => stroke.name));
                yield* Effect.acquireRelease(
                    Effect.sync(() => [
                        registerEmacsBindings(keymap),
                        registerModBindings(keymap),
                        registerEscapeClearsPendingSequence(keymap),
                        registerMetadataFields(keymap),
                        registerEnabledFields(keymap),
                        keymap.registerLayerFields({ scope: (value, context) => context.activeWhen({ get: () => holds(value), subscribe: (onChange) => registry.subscribe(stack, onChange) }) }),
                        keymap.registerBindingFields({ typing: (value, context) => Option.liftPredicate(value, (held) => held !== true).pipe(Option.match({ onNone: Function.constVoid, onSome: () => context.activeWhen({ get: () => !typing.get(), subscribe: typing.subscribe }) })) }),
                        keymap.appendBindingTransformer((binding, context) =>
                            Option.liftPredicate(binding, (held) => held['typing'] === true).pipe(
                                Option.match({
                                    onNone: Function.constVoid,
                                    onSome: (held) => {
                                        context.skipOriginal();
                                        context.add({ ...held, typing: !held.sequence.every(({ stroke }) => !stroke.ctrl && !stroke.meta && !stroke.super && ([...stroke.name].length === 1 || space.has(stroke.name))) });
                                    },
                                }),
                            ),
                        ),
                        keymap.intercept('key:after', ({ handled, focused, consume }) => {
                            Option.liftPredicate(consume, () => !handled && focused === null && !holds(Option.none())).pipe(
                                Option.match({
                                    onNone: Function.constVoid,
                                    onSome: (stop) => {
                                        stop({ preventDefault: true, stopPropagation: true });
                                    },
                                }),
                            );
                        }),
                        keymap.on('state', publish),
                        keymap.on('pendingSequence', publish),
                    ]),
                    (detach) => Effect.forEach(detach, (off) => Effect.sync(off), { discard: true }),
                );
                publish();
                return KeyMap.of({
                    register: ({ scope, priority, rows }) =>
                        keymap.registerLayer({
                            scope,
                            priority: PRIORITY.indexOf(priority) - PRIORITY.indexOf('default'),
                            commands: rows.flatMap(({ command, run }) =>
                                command.pipe(
                                    Option.map(({ id, title, category, enabled }) => ({ name: id, run, title, enabled, scope, ...(category === undefined ? {} : { category }) })),
                                    Option.toArray,
                                ),
                            ),
                            bindings: rows.flatMap(({ keys, desc, command, run }) =>
                                keys.map((key) => ({
                                    key,
                                    typing: true,
                                    cmd: command.pipe(
                                        Option.map(({ id }): string | (() => boolean) => id),
                                        Option.getOrElse(() => run),
                                    ),
                                    ...(desc === undefined ? {} : { desc }),
                                })),
                            ),
                        }),
                    keys: (action) => actions[action] ?? ACTIONS[action].keys,
                    display: (key) => keymap.formatKey(key),
                    scopes: (layers) => {
                        registry.set(stack, layers);
                    },
                    live: holds,
                    commands: () => {
                        const runnable = new Set(keymap.getCommands({ visibility: 'reachable' }).map(({ name }) => name));
                        return Array.dedupeWith(
                            keymap.getCommandEntries({ visibility: 'registered', filter: { scope: holds } }).flatMap(({ command, bindings }) =>
                                Option.toArray(
                                    Schema.decodeUnknownOption(Command)({
                                        ...command,
                                        id: command.name,
                                        enabled: runnable.has(command.name),
                                        ...Option.match(Array.head(bindings), { onNone: () => ({}), onSome: ({ sequence }) => ({ keys: sequence.map(({ display }) => display).join(' ') }) }),
                                    }),
                                ),
                            ),
                            (held, other) => held.id === other.id,
                        );
                    },
                    run: (id) => keymap.dispatchCommand(id).ok,
                });
            }),
        );

    // --- [OPERATIONS]

    static readonly subscribe = <const Rows extends readonly Row[]>(rows: Rows, priority: (typeof PRIORITY)[number] = 'default'): Subscription.Subscription<Rows[number]['message'], KeyMap> =>
        Subscription.direct(
            '@rasm/tui/KeyMap',
            [priority, ...rows.flatMap(({ on, desc, id, category, enabled }) => [Option.match(Option.fromUndefinedOr(on), { onNone: () => null, onSome: (held) => (Predicate.isString(held) ? held : held.chord) }), desc ?? null, id ?? null, category ?? null, enabled ?? null])],
            rows,
            (context, { drawn, emit, enter }) => {
                const keymap = Context.get(context, KeyMap);
                return keymap.register({
                    scope: Context.get(context, KeyMap.Scope),
                    priority,
                    rows: rows.map((row: Row, index) => ({
                        keys: Option.match(Option.fromUndefinedOr(row.on), { onNone: () => [], onSome: (held) => (Predicate.isString(held) ? keymap.keys(held) : [held.chord]) }),
                        desc: row.desc,
                        command: Option.map(
                            Option.liftPredicate(row, (held): held is Extract<Row, { readonly id: string }> => held.id !== undefined),
                            ({ id, desc, category, enabled }) => ({ id, title: desc, category, enabled }),
                        ),
                        run: () => {
                            const live = drawn();
                            enter((latest) => {
                                Array.get(latest, index).pipe(
                                    Option.filter(() => live),
                                    Option.match({ onNone: Function.constVoid, onSome: ({ message }) => emit(message) }),
                                );
                            });
                            return live;
                        },
                    })),
                });
            },
        );

    static readonly traverse = <A, Msg>(
        order: Array.NonEmptyReadonlyArray<A>,
        current: A,
        { to, desc = Function.constUndefined, along = ['next', 'previous'] }: { readonly to: (target: A) => Msg; readonly desc?: ((target: A) => string | undefined) | undefined; readonly along?: readonly Step[] | undefined },
    ): readonly { readonly on: Step; readonly message: Msg; readonly desc: string | undefined }[] =>
        along.map((on) => {
            const target = Array.getUnsafe(order, (Math.max(0, order.indexOf(current)) + ACTIONS[on].step + order.length) % order.length);
            return { on, message: to(target), desc: desc(target) };
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyMap };
