import type { Keymap, KeymapEvent, ReactiveMatcher } from '@opentui/keymap';
import { registerEmacsBindings, registerEscapeClearsPendingSequence, registerModBindings } from '@opentui/keymap/addons';
import { Array, Context, Effect, Equal, Function, Layer, Option, Predicate, Schema, type Scope } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Subscription, UiAtom } from 'effect/ui';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACTIONS = {
    dismiss: ['escape'],
    accept: ['return'],
    next: ['tab'],
    previous: ['shift+tab'],
    up: ['up'],
    down: ['down'],
    left: ['left'],
    right: ['right'],
    first: ['home'],
    last: ['end'],
    pageUp: ['pageup'],
    pageDown: ['pagedown'],
    toggle: ['space'],
} as const satisfies Record<string, Array.NonEmptyReadonlyArray<string>>;

const PRIORITY = ['fallback', 'default', 'override'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Hints = Schema.Struct({
    active: Schema.Array(Schema.Struct({ keys: Schema.String, label: Schema.String, continues: Schema.Boolean })),
    pending: Schema.Array(Schema.String),
});

// --- [SERVICES] ------------------------------------------------------------------------

class KeyMap extends Context.Service<
    KeyMap,
    {
        readonly register: (layer: { readonly scope: Option.Option<number>; readonly priority: (typeof PRIORITY)[number]; readonly bindings: readonly { readonly key: string; readonly desc?: string | undefined; readonly run: () => boolean }[] }) => () => void;
        readonly keys: (action: keyof typeof ACTIONS) => Array.NonEmptyReadonlyArray<string>;
        readonly display: (key: string) => string;
        readonly enter: (scope: number) => Effect.Effect<void, never, Scope.Scope>;
        readonly guard: (scope: number, contains: (target: object) => boolean) => Effect.Effect<void, never, Scope.Scope>;
    }
>()('@rasm/tui/keymap') {
    // --- [SCHEMAS]

    static readonly Scope = Context.Reference<Option.Option<number>>('@rasm/tui/KeyMap/Scope', { defaultValue: Option.none });

    static readonly Hints = Hints;

    // --- [STATE]

    static readonly hints = Atom.make<(typeof Hints)['Type']>({ active: [], pending: [] }).pipe(Atom.keepAlive);

    static readonly shared = UiAtom.share(KeyMap.hints, { name: 'KeyMap', schema: Hints });

    // --- [LAYERS]

    static readonly layer = <T extends object, E extends KeymapEvent>({ keymap, typing, actions = {} }: { readonly keymap: Keymap<T, E>; readonly typing: ReactiveMatcher; readonly actions?: Partial<Record<keyof typeof ACTIONS, Array.NonEmptyReadonlyArray<string>>> | undefined }) =>
        Layer.effect(
            KeyMap,
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const scopes = Atom.make<readonly number[]>([]).pipe(Atom.keepAlive);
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
                        keymap.registerLayerFields({ scope: (value, context) => context.activeWhen({ get: () => Equal.equals(value, Array.last(registry.get(scopes))), subscribe: (onChange) => registry.subscribe(scopes, onChange) }) }),
                        keymap.registerBindingFields({ typing: (value, context) => Option.liftPredicate(value, (held) => held !== true).pipe(Option.match({ onNone: Function.constVoid, onSome: () => context.activeWhen({ get: () => !typing.get(), subscribe: typing.subscribe }) })) }),
                        keymap.on('state', publish),
                        keymap.on('pendingSequence', publish),
                    ]),
                    (detach) => Effect.forEach(detach, (off) => Effect.sync(off), { discard: true }),
                );
                publish();
                return KeyMap.of({
                    register: ({ scope, priority, bindings }) =>
                        keymap.registerLayer({
                            scope,
                            priority: PRIORITY.indexOf(priority) - PRIORITY.indexOf('default'),
                            bindings: bindings.map(({ key, desc, run }) => ({ key, typing: !keymap.parseKeySequence(key).every(({ stroke }) => !stroke.ctrl && !stroke.meta && !stroke.super && ([...stroke.name].length === 1 || space.has(stroke.name))), cmd: run, ...(desc === undefined ? {} : { desc }) })),
                        }),
                    keys: (action) => actions[action] ?? ACTIONS[action],
                    display: (key) => keymap.formatKey(key),
                    enter: (scope) =>
                        Effect.acquireRelease(
                            Effect.sync(() => registry.update(scopes, Array.append(scope))),
                            () =>
                                Effect.sync(() =>
                                    registry.update(
                                        scopes,
                                        Array.filter((held) => held !== scope),
                                    ),
                                ),
                        ),
                    guard: (scope, contains) =>
                        Effect.acquireRelease(
                            Effect.sync(() =>
                                keymap.intercept('key:after', ({ handled, focused, consume }) => {
                                    Option.match(Array.last(registry.get(scopes)).pipe(Option.filter((live) => live === scope && !handled && !(focused !== null && contains(focused)))), { onNone: Function.constVoid, onSome: () => consume({ preventDefault: true, stopPropagation: true }) });
                                }),
                            ),
                            (off) => Effect.sync(off),
                        ),
                });
            }),
        );

    // --- [OPERATIONS]

    static readonly subscribe = <const Rows extends readonly { readonly on: keyof typeof ACTIONS | { readonly chord: string }; readonly message: unknown; readonly desc?: string | undefined }[]>(rows: Rows, priority: (typeof PRIORITY)[number] = 'default'): Subscription.Subscription<Rows[number]['message'], KeyMap> =>
        Subscription.direct('@rasm/tui/KeyMap', [priority, ...rows.flatMap(({ on, desc }) => [Predicate.isString(on) ? on : on.chord, desc ?? null])], rows, (context, { drawn, emit, enter }) => {
            const keymap = Context.get(context, KeyMap);
            return keymap.register({
                scope: Context.get(context, KeyMap.Scope),
                priority,
                bindings: rows.flatMap(({ on, desc }, index) =>
                    (Predicate.isString(on) ? keymap.keys(on) : [on.chord]).map((key) => ({
                        key,
                        desc,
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
                ),
            });
        });

    static readonly cycle = <A>(order: Array.NonEmptyReadonlyArray<A>, current: A, step: number): A => Array.getUnsafe(order, (Math.max(0, order.indexOf(current)) + step + order.length) % order.length);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyMap };
