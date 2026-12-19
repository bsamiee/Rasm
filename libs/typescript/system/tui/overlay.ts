import { OpenTui, OpenTuiSubscription } from '@effect/ui-opentui';
import { type BaseRenderable, type BoxRenderable, CliRenderEvents, type Renderable } from '@opentui/core';
import type { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Context, Deferred, Effect, Function, Layer, Number, Option, pipe, Queue, Record, Ref, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, Component, Mount, UiAtom, UiSchema, type View } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Theme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Requirements = KeyMap | AtomRegistry.AtomRegistry;

type Ground = (typeof ColorScheme.Ground)['Type'];

type Reservation = { readonly node: BoxRenderable; readonly side: (typeof Side)['Type']; readonly extent: number };

type Spec<A, P, E> = {
    readonly kind?: (typeof Kind)['Type'] | undefined;
    readonly placement?: (typeof Placement)['Type'] | undefined;
    readonly frame?: Pick<NonNullable<Parameters<Theme['frame']>[0]>, 'title' | 'border'> | undefined;
    readonly result: Schema.Codec<A, unknown>;
    readonly content: Component.Mountable<P, E, Requirements>;
    readonly props: (layer: { readonly ground: Ground }) => P;
    readonly settle: (event: E) => Option.Option<A>;
    readonly close?: (() => Effect.Effect<Option.Option<A>>) | undefined;
};

type Entry = {
    readonly id: number;
    readonly kind: (typeof Kind)['Type'];
    readonly placement: (typeof Placement)['Type'];
    readonly frame: Spec<unknown, unknown, unknown>['frame'];
    readonly done: Deferred.Deferred<unknown>;
    readonly close: Option.Option<() => Effect.Effect<Option.Option<unknown>>>;
    readonly draw: (h: OpenTui.H<(typeof Message)['Type']>, ground: Ground) => View.Child<(typeof Message)['Type'], Requirements>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const alignment = {
    start: { flex: 'flex-start', at: Function.identity<number> },
    center: { flex: 'center', at: (origin: number, extent: number, room: number) => origin + Math.floor((extent - room) / 2) },
    end: { flex: 'flex-end', at: (origin: number, extent: number, room: number) => origin + extent - room },
} as const;

const sides = { top: { origin: 'y', extent: 'height', align: 'start' }, bottom: { origin: 'y', extent: 'height', align: 'end' }, left: { origin: 'x', extent: 'width', align: 'start' }, right: { origin: 'x', extent: 'width', align: 'end' } } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Kind = Schema.TaggedUnion({ Modal: {}, Popover: {}, Notification: {} });

const Size = Schema.Struct({ width: Schema.Finite, height: Schema.Finite });
const Rect = Schema.Struct({ x: Schema.Finite, y: Schema.Finite, ...Size.fields });
const Side = Schema.Literals(Struct.keys(sides));
const Align = Schema.Literals(Struct.keys(alignment));

const Placement = Schema.TaggedUnion({ Center: {}, Edge: { side: Side, align: Align }, Anchored: { anchor: Rect, align: Align } });

const Message = UiSchema.TaggedEnum({ Settled: { id: Schema.Int, value: Schema.Unknown }, Dismissed: { id: Schema.Int }, Measured: { id: Schema.Int, size: Size } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const flexPlacement = Placement.match({
    Center: (): OpenTui.TagStyleMap['box'] => ({ justifyContent: alignment.center.flex, alignItems: alignment.center.flex }),
    Edge: ({ side, align }): OpenTui.TagStyleMap['box'] => {
        const edge = sides[side];
        const cross = alignment[align].flex;
        const along = alignment[edge.align].flex;
        return edge.origin === 'y' ? { justifyContent: along, alignItems: cross } : { alignItems: along, justifyContent: cross };
    },
    Anchored: (): OpenTui.TagStyleMap['box'] => ({}),
});

const offsetWithin = (area: typeof Rect.Type, size: typeof Size.Type, align: typeof Align.Type, axis: Pick<(typeof sides)[keyof typeof sides], 'origin' | 'extent'>) => Math.max(0, alignment[align].at(area[axis.origin], area[axis.extent], size[axis.extent]));

const resizes = (node: BoxRenderable) =>
    Stream.callback<BoxRenderable>((queue) => {
        const report = () => {
            Queue.offerUnsafe(queue, node);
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
    });

// --- [SERVICES] ------------------------------------------------------------------------

class Settle extends Command.Service<Settle>()('@rasm/tui/Overlay/Settle', { args: { outcome: Schema.Union([Message.cases.Settled, Message.cases.Dismissed]) } }) {}

const make = Effect.fnUntraced(function* ({ size, focused }: { readonly size: (typeof Size)['Type']; readonly focused: () => Renderable | null }) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const keymap = yield* KeyMap;
    const host = yield* OpenTui.Host;
    const events = yield* OpenTuiSubscription.GlobalEvents;
    const counter = yield* Ref.make(0);
    const restack = (change: (stack: readonly Entry[]) => readonly Entry[]) => {
        registry.update(Overlay.stack, change);
        keymap.scopes(registry.get(Overlay.stack).map(({ id, kind }) => ({ scope: id, blocks: Kind.guards.Modal(kind) })));
    };
    const pending = (id: number) => Effect.sync(() => Array.findFirst(registry.get(Overlay.stack), (held) => held.id === id));
    const finish = (id: number, value: unknown) =>
        pending(id).pipe(
            Effect.flatMap((current) =>
                current.pipe(
                    Option.map(({ done }) => Deferred.succeed(done, value)),
                    Effect.transposeOption,
                ),
            ),
            Effect.asVoid,
        );
    registry.set(Overlay.viewport, Option.some(size));
    yield* Effect.acquireRelease(
        Effect.sync(() =>
            events.listen('resize', ({ width, height }) => {
                registry.set(Overlay.viewport, Option.some({ width, height }));
            }),
        ),
        (detach) => Effect.sync(detach),
    );
    return {
        open: Effect.fnUntraced(function* <A, P, E>({ result, content, props, settle, close, kind = Kind.cases.Modal.make({}), placement = Placement.cases.Center.make({}), frame }: Spec<A, P, E>) {
            const id = yield* Ref.getAndUpdate(counter, Number.increment);
            const done = yield* Deferred.make<unknown>();
            const scoped = Component.provide(content, Layer.succeed(KeyMap.Scope, Option.some(id)));
            const entry: Entry = {
                id,
                kind,
                placement,
                frame,
                done,
                close: Option.fromUndefinedOr(close),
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
                    const opener = Option.liftPredicate(kind, Kind.guards.Modal).pipe(Option.flatMapNullishOr(focused));
                    Option.toArray(opener).forEach((held) => host.blur(held));
                    restack((stack) =>
                        pipe(
                            Kind.guards.Notification(kind) ? Option.none() : Array.findFirstIndex(stack, (held) => Kind.guards.Notification(held.kind)),
                            Option.flatMap((band) => Array.insertAt(stack, band, entry)),
                            Option.getOrElse(() => Array.append(stack, entry)),
                        ),
                    );
                    return opener;
                }),
                (opener) =>
                    Effect.sync(() => {
                        restack(Array.filter((held) => held.id !== id));
                        Option.toArray(opener)
                            .filter((held) => !held.isDestroyed)
                            .forEach((held) => host.focus(held));
                    }),
            );
            return yield* Deferred.await(done).pipe(Effect.flatMap(Schema.decodeUnknownEffect(result)), Effect.orDie);
        }, Effect.scoped),
        settle: finish,
        close: (id: number) =>
            pending(id).pipe(
                Effect.flatMap((current) =>
                    current.pipe(
                        Option.flatMap(({ close }) => close),
                        Option.map((request) => request()),
                        Effect.transposeOption,
                    ),
                ),
                Effect.map(Option.flatten),
                Effect.flatMap(Option.match({ onNone: () => Effect.succeed(false), onSome: (value) => Effect.as(finish(id, value), true) })),
            ),
    };
});

class Overlay extends Context.Service<Overlay>()('@rasm/tui/overlay', { make }) {
    // --- [SCHEMAS]

    static readonly Kind = Kind;

    static readonly Placement = Placement;

    static readonly Rect = Rect;

    // --- [STATE]

    static readonly stack = Atom.make<readonly Entry[]>([]).pipe(Atom.keepAlive);

    static readonly viewport = Atom.make<Option.Option<(typeof Size)['Type']>>(Option.none()).pipe(Atom.keepAlive);

    static readonly shared = { layers: UiAtom.share(Overlay.stack, { name: 'Overlay' }), viewport: UiAtom.share(Overlay.viewport, { name: 'Viewport' }) };

    static readonly #reserved = Atom.make<readonly Reservation[]>([]).pipe(Atom.keepAlive);

    static readonly #insets = UiAtom.share(
        Atom.make((get) => {
            const reservations = Array.groupBy(get(Overlay.#reserved), ({ side }) => side);
            return Record.map(sides, (_, side) => Number.sumAll((reservations[side] ?? []).map(({ extent }) => extent)));
        }),
        { name: 'Insets' },
    );

    // --- [MOUNTS]

    static readonly measure = Mount.makeStream('@rasm/tui/Overlay/Measure', {}, resizes);

    static readonly reserve = Mount.makeStream('@rasm/tui/Overlay/Reserve', { args: { side: Side } }, (node: BoxRenderable, { side }) =>
        Stream.unwrap(
            AtomRegistry.AtomRegistry.useSync((registry) => {
                const others = Array.filter<Reservation>((held) => held.node !== node);
                return resizes(node).pipe(
                    Stream.tap((box) => Effect.sync(() => registry.update(Overlay.#reserved, (held) => Array.append(others(held), { node, side, extent: box[sides[side].extent] })))),
                    Stream.drain,
                    Stream.ensuring(Effect.sync(() => registry.update(Overlay.#reserved, others))),
                );
            }),
        ),
    );

    static readonly #trap = Mount.makeStream('@rasm/tui/Overlay/Trap', { args: { id: Schema.Int } }, (node: BoxRenderable, { id }) =>
        Stream.callback<never, never, KeyMap>(() =>
            KeyMap.use((keymap) =>
                Effect.acquireRelease(
                    Effect.sync(() => {
                        const depth = (layer: BaseRenderable) => Array.findFirstIndex(node.parent?.getChildren() ?? [], (held) => held === layer);
                        const beneath = (target: BaseRenderable) =>
                            pipe(
                                Array.unfold<BaseRenderable | null, BaseRenderable>(target, (at) => Option.map(Option.fromNullishOr(at), (held) => [held, held.parent])),
                                Array.findFirst((at) => at.parent === node.parent),
                                Option.flatMap((layer) => depth(layer).pipe(Option.zipWith(depth(node), (at, own) => at < own))),
                                Option.getOrElse(() => true),
                            );
                        const reclaim = (target: Renderable | null, previous: Renderable | null) =>
                            Array.fromNullishOr(target)
                                .filter((held) => keymap.live(Option.some(id)) && beneath(held))
                                .forEach((held) =>
                                    Option.fromNullishOr(previous).pipe(
                                        Option.filter((prior) => !prior.isDestroyed && !beneath(prior)),
                                        Option.match({ onNone: () => held.blur(), onSome: (prior) => prior.focus() }),
                                    ),
                                );
                        node.ctx.on(CliRenderEvents.FOCUSED_RENDERABLE, reclaim);
                        reclaim(node.ctx.currentFocusedRenderable, null);
                        return reclaim;
                    }),
                    (reclaim) =>
                        Effect.sync(() => {
                            node.ctx.off(CliRenderEvents.FOCUSED_RENDERABLE, reclaim);
                        }),
                ),
            ),
        ),
    );

    // --- [COMPOSITION]

    static readonly #place = ({ placement, bounds, area, inner, size }: { readonly placement: typeof Placement.Type; readonly bounds: typeof Size.Type; readonly area: typeof Rect.Type; readonly inner: typeof Rect.Type; readonly size: typeof Size.Type }) =>
        Placement.match(placement, {
            Center: () => ({ left: offsetWithin(area, size, 'center', sides.left), top: offsetWithin(area, size, 'center', sides.top) }),
            Edge: ({ side, align }) => {
                const dock = sides[side];
                const along = dock.align === 'start' ? inner[dock.origin] : offsetWithin(inner, size, dock.align, dock);
                return dock.origin === 'y' ? { left: offsetWithin(inner, size, align, sides.left), top: along } : { left: along, top: offsetWithin(inner, size, align, sides.top) };
            },
            Anchored: ({ anchor, align }) => {
                const below = bounds.height - anchor.y - anchor.height;
                const opens = below >= size.height || below >= anchor.y;
                return { left: Number.clamp(offsetWithin(anchor, size, align, sides.left), { minimum: 0, maximum: Math.max(0, bounds.width - size.width) }), top: opens ? anchor.y + anchor.height : Math.max(0, anchor.y - size.height), maxHeight: Math.max(below, anchor.y) };
            },
        });

    static readonly Host = Component.provide(
        OpenTui.component({ name: 'Overlay', model: Schema.Struct({ sizes: Schema.Record(Schema.String, Size) }), message: Message, reads: { theme: Theme.shared, layers: Overlay.shared.layers, viewport: Overlay.shared.viewport, insets: Overlay.#insets } }).make({
            init: () => ({ sizes: {} }),
            update: ($, message) =>
                Message.matchOrElse(
                    message,
                    {
                        Measured: ({ id, size }) => {
                            const live = new Set($.reads.layers.map((held) => String(held.id)));
                            return $.evolve({ sizes: Record.filter(Record.set($.model.sizes, String(id), size), (_, key) => live.has(key)) });
                        },
                    },
                    (outcome) => $.run(Settle.make({ outcome })),
                ),
            view: (h, model) => {
                const { theme, layers, viewport, insets } = h.reads;
                const first = Array.findFirstIndex(layers, ({ kind }) => Kind.guards.Modal(kind));
                const edge = theme.space('inset');
                return h.box.style({ position: 'absolute', top: 0, left: 0 }).children(
                    Option.match(viewport, {
                        onNone: () => [],
                        onSome: (bounds) => {
                            const area = { x: insets.left, y: insets.top, width: Math.max(0, bounds.width - insets.left - insets.right), height: Math.max(0, bounds.height - insets.top - insets.bottom) };
                            const inner = { x: area.x + edge.x, y: area.y + edge.y, width: area.width - 2 * edge.x, height: area.height - 2 * edge.y };
                            return layers.map((entry, index) => {
                                const ground = Theme.elevation(index + 1);
                                const frame = h.box
                                    .style({ ...UndefinedOr.match(entry.frame, { onUndefined: () => ({}), onDefined: (spec) => ({ ...theme.frame({ ...spec, ground, focused: Kind.guards.Modal(entry.kind) }), ...theme.inset('inset') }) }), ...theme.bounds(area), flexDirection: 'column' })
                                    .children(entry.draw(h, ground));
                                const placed = () =>
                                    h.box
                                        .key(String(entry.id))
                                        .onMount(Overlay.measure().pipe(Mount.map(({ width, height }) => Message.Measured({ id: entry.id, size: { width, height } }))))
                                        .style({ position: 'absolute', ...Overlay.#place({ placement: entry.placement, bounds, area, inner, size: model.sizes[String(entry.id)] ?? { width: 0, height: 0 } }) })
                                        .children(frame);
                                const backdrop = (paint: boolean) =>
                                    h.box
                                        .style({
                                            position: 'absolute',
                                            top: 0,
                                            left: 0,
                                            ...bounds,
                                            ...(paint &&
                                                Option.contains(first, index) &&
                                                theme.scrim().pipe(
                                                    Option.map((backgroundColor) => ({ backgroundColor })),
                                                    Option.getOrUndefined,
                                                )),
                                        })
                                        .on('mousedown', () => Message.Dismissed({ id: entry.id }), { preventDefault: true });
                                return Kind.match(entry.kind, {
                                    Modal: () =>
                                        h.box
                                            .key(String(entry.id))
                                            .onMount(Overlay.#trap({ id: entry.id }))
                                            .style({ position: 'absolute', top: 0, left: 0, ...bounds, flexDirection: 'column', paddingLeft: edge.x + insets.left, paddingRight: edge.x + insets.right, paddingTop: edge.y + insets.top, paddingBottom: edge.y + insets.bottom, ...flexPlacement(entry.placement) })
                                            .children(
                                                backdrop(true),
                                                Placement.matchOrElse(entry.placement, { Anchored: placed }, () => frame),
                                            ),
                                    Popover: () =>
                                        h.box
                                            .key(String(entry.id))
                                            .style({ position: 'absolute', top: 0, left: 0, ...bounds })
                                            .children(backdrop(false), placed()),
                                    Notification: placed,
                                });
                            });
                        },
                    }),
                );
            },
        }),
        Settle.toLayer(
            Overlay.useSync(
                ({ settle, close }) =>
                    ({ outcome }) =>
                        outcome._tag === 'Settled' ? settle(outcome.id, outcome.value) : Effect.asVoid(close(outcome.id)),
            ),
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
