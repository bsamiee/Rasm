import { OpenTui, OpenTuiSubscription } from '@effect/ui-opentui';
import { type BaseRenderable, type BoxRenderable, isRenderable, type Renderable } from '@opentui/core';
import type { ColorScheme } from '@rasm/color/scheme';
import { Array, Context, Deferred, Effect, Function, Layer, Match, Number, Option, Queue, Record, Ref, Schema, Stream } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, Component, Mount, UiAtom, UiSchema, type View } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Theme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Requirements = KeyMap | AtomRegistry.AtomRegistry | Settle;

type Spec<A, P, E> = {
    readonly kind: (typeof Kind)['Type'];
    readonly placement: (typeof Placement)['Type'];
    readonly frame?: Pick<NonNullable<Parameters<Theme['frame']>[0]>, 'title' | 'border'> | undefined;
    readonly result: Schema.Codec<A, unknown>;
    readonly content: Component.Mountable<P, E, Requirements>;
    readonly props: (layer: { readonly ground: (typeof ColorScheme.Ground)['Type'] }) => P;
    readonly settle: (event: E) => Option.Option<A>;
};

type Entry = Pick<Spec<unknown, unknown, unknown>, 'kind' | 'placement' | 'frame'> & {
    readonly id: number;
    readonly done: Deferred.Deferred<unknown>;
    readonly draw: (h: OpenTui.H<(typeof Message)['Type']>, ground: (typeof ColorScheme.Ground)['Type']) => View.Child<(typeof Message)['Type'], Requirements>;
};

// --- [MODELS] --------------------------------------------------------------------------

const Size = Schema.Struct({ width: Schema.Finite, height: Schema.Finite });

const Rect = Schema.Struct({ x: Schema.Finite, y: Schema.Finite, ...Size.fields });

const Align = Schema.Literals(['start', 'center', 'end']);

const Kind = Schema.TaggedUnion({ Modal: {}, Popover: {}, Notification: {} });

const Placement = Schema.TaggedUnion({
    Center: {},
    Edge: { side: Schema.Literals(['top', 'bottom', 'left', 'right']), align: Align },
    Anchored: { anchor: Rect, align: Align },
});

const Message = UiSchema.TaggedEnum({ Settled: { id: Schema.Int, value: Schema.Unknown }, Measured: { id: Schema.Int, size: Size } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const FLEX = { start: 'flex-start', center: 'center', end: 'flex-end' } as const;

const flow = Placement.match({
    Center: () => ({ justifyContent: FLEX.center, alignItems: FLEX.center }),
    Edge: ({ side, align }) =>
        Match.value(side).pipe(
            Match.when('top', () => ({ justifyContent: FLEX.start, alignItems: FLEX[align] })),
            Match.when('bottom', () => ({ justifyContent: FLEX.end, alignItems: FLEX[align] })),
            Match.when('left', () => ({ alignItems: FLEX.start, justifyContent: FLEX[align] })),
            Match.orElse(() => ({ alignItems: FLEX.end, justifyContent: FLEX[align] })),
        ),
    Anchored: () => ({}),
});

const along = ({ start, extent, room, align }: { readonly start: number; readonly extent: number; readonly room: number; readonly align: (typeof Align)['Type'] }) =>
    Math.max(
        0,
        Match.value(align).pipe(
            Match.when('start', () => start),
            Match.when('center', () => start + Math.floor((extent - room) / 2)),
            Match.orElse(() => start + extent - room),
        ),
    );

// --- [SERVICES] ------------------------------------------------------------------------

class Settle extends Command.Service<Settle>()('@rasm/tui/Overlay/Settle', { args: { id: Schema.Int, value: Schema.Unknown } }) {}

class Overlay extends Context.Service<
    Overlay,
    {
        readonly open: <A, P, E>(spec: Spec<A, P, E>) => Effect.Effect<A>;
        readonly settle: (id: number, value: unknown) => Effect.Effect<void>;
    }
>()('@rasm/tui/overlay') {
    // --- [SCHEMAS]

    static readonly Kind = Kind;

    static readonly Placement = Placement;

    static readonly Rect = Rect;

    static readonly Settle = Settle;

    // --- [STATE]

    static readonly stack = Atom.make<readonly Entry[]>([]).pipe(Atom.keepAlive);

    static readonly viewport = Atom.make<Option.Option<(typeof Size)['Type']>>(Option.none()).pipe(Atom.keepAlive);

    static readonly shared = { layers: UiAtom.share(Overlay.stack, { name: 'Overlay' }), viewport: UiAtom.share(Overlay.viewport, { name: 'Viewport' }) };

    // --- [LAYERS]

    static readonly layer = ({ size, focused }: { readonly size: (typeof Size)['Type']; readonly focused: () => Renderable | null }) =>
        Settle.toLayer(
            Overlay.useSync(
                (overlay) =>
                    ({ id, value }: { readonly id: number; readonly value: unknown }) =>
                        overlay.settle(id, value),
            ),
        ).pipe(
            Layer.provideMerge(
                Layer.effect(
                    Overlay,
                    Effect.gen(function* () {
                        const registry = yield* AtomRegistry.AtomRegistry;
                        const keymap = yield* KeyMap;
                        const host = yield* OpenTui.Host;
                        const events = yield* OpenTuiSubscription.GlobalEvents;
                        const counter = yield* Ref.make(0);
                        registry.set(Overlay.viewport, Option.some(size));
                        yield* Effect.acquireRelease(
                            Effect.sync(() =>
                                events.listen('resize', ({ width, height }) => {
                                    registry.set(Overlay.viewport, Option.some({ width, height }));
                                }),
                            ),
                            (detach) => Effect.sync(detach),
                        );
                        return Overlay.of({
                            open: Effect.fnUntraced(function* <A, P, E>({ result, content, props, settle, ...spec }: Spec<A, P, E>) {
                                const id = yield* Ref.getAndUpdate(counter, Number.increment);
                                const done = yield* Deferred.make<unknown>();
                                const modal = Kind.guards.Modal(spec.kind);
                                const scoped = Component.provide(content, Layer.succeed(KeyMap.Scope, Option.some(id)));
                                const entry: Entry = {
                                    ...spec,
                                    id,
                                    done,
                                    draw: (h, ground) =>
                                        scoped(h, {
                                            key: String(id),
                                            props: props({ ground }),
                                            onEmit: (event) =>
                                                settle(event).pipe(
                                                    Option.map((value) => Message.Settled({ id, value })),
                                                    Option.getOrUndefined,
                                                ),
                                        }),
                                };
                                yield* Effect.acquireRelease(
                                    Effect.sync(() => {
                                        const saved = Option.fromNullishOr(modal ? focused() : null);
                                        saved.pipe(Option.match({ onNone: Function.constVoid, onSome: host.blur }));
                                        registry.update(Overlay.stack, Array.append(entry));
                                        return saved;
                                    }),
                                    (saved) =>
                                        Effect.sync(() => {
                                            registry.update(
                                                Overlay.stack,
                                                Array.filter((held) => held.id !== id),
                                            );
                                            saved.pipe(
                                                Option.filter((node) => !node.isDestroyed),
                                                Option.match({ onNone: Function.constVoid, onSome: host.focus }),
                                            );
                                        }),
                                );
                                yield* Effect.when(keymap.enter(id), Effect.succeed(modal));
                                return yield* Deferred.await(done).pipe(Effect.flatMap(Schema.decodeUnknownEffect(result)), Effect.orDie);
                            }, Effect.scoped),
                            settle: (id, value) =>
                                Array.findFirst(registry.get(Overlay.stack), (held) => held.id === id).pipe(
                                    Option.map(({ done }) => Deferred.succeed(done, value)),
                                    Effect.transposeOption,
                                    Effect.asVoid,
                                ),
                        });
                    }),
                ),
            ),
        );

    // --- [GEOMETRY]

    static readonly #place = ({ placement, viewport, size, edge }: { readonly placement: (typeof Placement)['Type']; readonly viewport: (typeof Size)['Type']; readonly size: (typeof Size)['Type']; readonly edge: { readonly x: number; readonly y: number } }) =>
        Placement.match(placement, {
            Center: () => ({ left: along({ start: 0, extent: viewport.width, room: size.width, align: 'center' }), top: along({ start: 0, extent: viewport.height, room: size.height, align: 'center' }) }),
            Edge: ({ side, align }) => {
                const across = { left: along({ start: edge.x, extent: viewport.width - 2 * edge.x, room: size.width, align }), top: along({ start: edge.y, extent: viewport.height - 2 * edge.y, room: size.height, align }) };
                return Match.value(side).pipe(
                    Match.when('top', () => ({ left: across.left, top: edge.y })),
                    Match.when('bottom', () => ({ left: across.left, top: Math.max(0, viewport.height - size.height - edge.y) })),
                    Match.when('left', () => ({ left: edge.x, top: across.top })),
                    Match.orElse(() => ({ left: Math.max(0, viewport.width - size.width - edge.x), top: across.top })),
                );
            },
            Anchored: ({ anchor, align }) => {
                const below = viewport.height - anchor.y - anchor.height;
                const opens = below >= size.height || below >= anchor.y;
                return {
                    left: Number.clamp(along({ start: anchor.x, extent: anchor.width, room: size.width, align }), { minimum: 0, maximum: Math.max(0, viewport.width - size.width) }),
                    top: opens ? anchor.y + anchor.height : Math.max(0, anchor.y - size.height),
                    maxHeight: opens ? below : anchor.y,
                };
            },
        });

    static readonly #measure = Mount.makeStream('@rasm/tui/Overlay/Size', {}, (node: BoxRenderable) =>
        Stream.callback<(typeof Size)['Type']>((queue) => {
            const report = () => {
                Queue.offerUnsafe(queue, { width: node.width, height: node.height });
            };
            return Effect.acquireRelease(
                Effect.sync(() => {
                    report();
                    node.on('resize', report);
                }),
                () =>
                    Effect.sync(() => {
                        node.off('resize', report);
                    }),
            );
        }),
    );

    static readonly #guard = Mount.makeStream('@rasm/tui/Overlay/Guard', { args: { id: Schema.Int } }, (node: BoxRenderable, { id }) =>
        Stream.callback<never, never, KeyMap>(() =>
            KeyMap.use((keymap) =>
                keymap.guard(
                    id,
                    (target) =>
                        isRenderable(target) &&
                        Array.prepend(
                            Array.unfold<BaseRenderable | null, BaseRenderable>(target.parent, (at) => Option.map(Option.fromNullishOr(at), (parent) => [parent, parent.parent])),
                            target,
                        ).includes(node),
                ),
            ),
        ),
    );

    // --- [COMPOSITION]

    static readonly Host = OpenTui.component({
        name: 'Overlay',
        model: Schema.Struct({ sizes: Schema.Record(Schema.String, Size) }),
        message: Message,
        reads: { theme: Theme.shared, layers: Overlay.shared.layers, viewport: Overlay.shared.viewport },
    }).make({
        init: () => ({ sizes: {} }),
        update: ($, message) =>
            Message.match(message, {
                Settled: ({ id, value }) => $.run(Settle.make({ id, value })),
                Measured: ({ id, size }) => $.evolve({ sizes: Record.filter(Record.set($.model.sizes, String(id), size), (_, key) => $.reads.layers.some((held) => String(held.id) === key)) }),
            }),
        view: (h, model) => {
            const { theme, layers, viewport } = h.reads;
            const first = Array.findFirstIndex(layers, ({ kind }) => Kind.guards.Modal(kind));
            return h.box.style({ position: 'absolute', top: 0, left: 0 }).children(
                Option.match(viewport, {
                    onNone: () => [],
                    onSome: (bounds) =>
                        layers.map((entry, index) => {
                            const ground = Theme.elevation(index + 1);
                            const frame = h.box
                                .style({
                                    ...Option.fromUndefinedOr(entry.frame).pipe(Option.match({ onNone: () => ({}), onSome: (spec) => ({ ...theme.frame({ ...spec, ground, focused: Kind.guards.Modal(entry.kind) }), ...theme.inset('inset') }) })),
                                    ...theme.bounds(bounds),
                                    flexDirection: 'column',
                                })
                                .children(entry.draw(h, ground));
                            const placed = h.box
                                .key(String(entry.id))
                                .onMount(Overlay.#measure().pipe(Mount.map((size) => Message.Measured({ id: entry.id, size }))))
                                .style({
                                    position: 'absolute',
                                    ...Overlay.#place({ placement: entry.placement, viewport: bounds, size: Option.getOrElse(Record.get(model.sizes, String(entry.id)), () => ({ width: 0, height: 0 })), edge: theme.space('inset') }),
                                })
                                .children(frame);
                            return Kind.match(entry.kind, {
                                Modal: () =>
                                    h.box
                                        .key(String(entry.id))
                                        .onMount(Overlay.#guard({ id: entry.id }))
                                        .style({
                                            position: 'absolute',
                                            top: 0,
                                            left: 0,
                                            ...bounds,
                                            flexDirection: 'column',
                                            ...theme.inset('inset'),
                                            ...flow(entry.placement),
                                            ...theme.scrim().pipe(
                                                Option.filter(() => Option.contains(first, index)),
                                                Option.match({ onNone: () => ({}), onSome: (backgroundColor) => ({ backgroundColor }) }),
                                            ),
                                        })
                                        .children(Placement.match(entry.placement, { Center: () => frame, Edge: () => frame, Anchored: () => placed })),
                                Popover: () => placed,
                                Notification: () => placed,
                            });
                        }),
                }),
            );
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
