import { OpenTui, OpenTuiSubscription } from '@effect/ui-opentui';
import { type BaseRenderable, type BoxRenderable, CliRenderEvents, type Renderable } from '@opentui/core';
import type { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Context, Deferred, Effect, Function, Layer, Match, Number, Option, pipe, Queue, Record, Ref, Schema, Stream } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, Component, Mount, UiAtom, UiSchema, type View } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Theme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Requirements = KeyMap | AtomRegistry.AtomRegistry | Settle;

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

const FLEX = { start: 'flex-start', center: 'center', end: 'flex-end' } as const;

const AXIS = { top: 'height', bottom: 'height', left: 'width', right: 'width' } as const satisfies Record.ReadonlyRecord<(typeof Side)['Type'], 'width' | 'height'>;

// --- [MODELS] --------------------------------------------------------------------------

const Size = Schema.Struct({ width: Schema.Finite, height: Schema.Finite });

const Rect = Schema.Struct({ x: Schema.Finite, y: Schema.Finite, ...Size.fields });

const Align = Schema.Literals(['start', 'center', 'end']);

const Side = Schema.Literals(['top', 'bottom', 'left', 'right']);

const Kind = Schema.TaggedUnion({ Modal: {}, Popover: {}, Notification: {} });

const Placement = Schema.TaggedUnion({
    Center: {},
    Edge: { side: Side, align: Align },
    Anchored: { anchor: Rect, align: Align },
});

const Outcome = Schema.TaggedUnion({ Answered: { id: Schema.Int, value: Schema.Unknown }, Dismissed: { id: Schema.Int } });

const Message = UiSchema.TaggedEnum({ Settled: { id: Schema.Int, value: Schema.Unknown }, Dismissed: { id: Schema.Int }, Measured: { id: Schema.Int, size: Size } });

// --- [OPERATIONS] ----------------------------------------------------------------------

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

class Overlay extends Context.Service<
    Overlay,
    {
        readonly open: <A, P, E>(spec: Spec<A, P, E>) => Effect.Effect<A>;
        readonly settle: (id: number, value: unknown) => Effect.Effect<void>;
        readonly close: (id: number) => Effect.Effect<boolean>;
    }
>()('@rasm/tui/overlay') {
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
        Atom.make((get) =>
            Record.map(AXIS, (_, side) =>
                Number.sumAll(
                    get(Overlay.#reserved)
                        .filter((held) => held.side === side)
                        .map(({ extent }) => extent),
                ),
            ),
        ),
        { name: 'Insets' },
    );

    // --- [LAYERS]

    static readonly layer = ({ size, focused }: { readonly size: (typeof Size)['Type']; readonly focused: () => Renderable | null }) =>
        Settle.toLayer(
            Overlay.useSync(
                (overlay) =>
                    ({ outcome }: { readonly outcome: (typeof Outcome)['Type'] }) =>
                        Outcome.match(outcome, {
                            Answered: ({ id, value }) => overlay.settle(id, value),
                            Dismissed: ({ id }) => Effect.asVoid(overlay.close(id)),
                        }),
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
                        const restack = (change: (stack: readonly Entry[]) => readonly Entry[]) => {
                            registry.update(Overlay.stack, change);
                            keymap.scopes(registry.get(Overlay.stack).map(({ id, kind }) => ({ scope: id, blocks: Kind.guards.Modal(kind) })));
                        };
                        const finish = (id: number, value: unknown) =>
                            Array.findFirst(registry.get(Overlay.stack), (held) => held.id === id).pipe(
                                Option.map(({ done }) => Deferred.succeed(done, value)),
                                Effect.transposeOption,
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
                        return Overlay.of({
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
                                        const opener = Option.fromNullishOr(Kind.guards.Modal(kind) ? focused() : null);
                                        Option.match(opener, { onNone: Function.constVoid, onSome: host.blur });
                                        restack((stack) =>
                                            pipe(
                                                Array.findFirstIndex(stack, (held) => Kind.guards.Notification(held.kind)),
                                                Option.filter(() => !Kind.guards.Notification(kind)),
                                                Option.flatMap((band) => Array.insertAt(stack, band, entry)),
                                                Option.getOrElse(() => Array.append(stack, entry)),
                                            ),
                                        );
                                        return opener;
                                    }),
                                    (opener) =>
                                        Effect.sync(() => {
                                            restack(Array.filter((held) => held.id !== id));
                                            opener.pipe(
                                                Option.filter((node) => !node.isDestroyed),
                                                Option.match({ onNone: Function.constVoid, onSome: host.focus }),
                                            );
                                        }),
                                );
                                return yield* Deferred.await(done).pipe(Effect.flatMap(Schema.decodeUnknownEffect(result)), Effect.orDie);
                            }, Effect.scoped),
                            settle: finish,
                            close: (id) =>
                                Array.findFirst(registry.get(Overlay.stack), (held) => held.id === id).pipe(
                                    Option.flatMap(({ close }) => close),
                                    Option.match({
                                        onNone: () => Effect.succeed(false),
                                        onSome: (request) =>
                                            Effect.flatMap(
                                                request(),
                                                Option.match({
                                                    onNone: () => Effect.succeed(false),
                                                    onSome: (value) => Effect.as(finish(id, value), true),
                                                }),
                                            ),
                                    }),
                                ),
                        });
                    }),
                ),
            ),
        );

    // --- [MOUNTS]

    static readonly measure = Mount.makeStream('@rasm/tui/Overlay/Measure', {}, resizes);

    static readonly reserve = Mount.makeStream('@rasm/tui/Overlay/Reserve', { args: { side: Side } }, (node: BoxRenderable, { side }) =>
        Stream.unwrap(
            AtomRegistry.AtomRegistry.useSync((registry) => {
                const others = Array.filter<Reservation>((held) => held.node !== node);
                return resizes(node).pipe(
                    Stream.tap((box) => Effect.sync(() => registry.update(Overlay.#reserved, (held) => Array.append(others(held), { node, side, extent: box[AXIS[side]] })))),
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
                        const reclaim = (target: Renderable | null, previous: Renderable | null) => {
                            Option.fromNullishOr(target).pipe(
                                Option.filter((held) => keymap.live(Option.some(id)) && beneath(held)),
                                Option.match({
                                    onNone: Function.constVoid,
                                    onSome: (held) =>
                                        Option.fromNullishOr(previous).pipe(
                                            Option.filter((prior) => !prior.isDestroyed && !beneath(prior)),
                                            Option.match({
                                                onNone: () => {
                                                    held.blur();
                                                },
                                                onSome: (prior) => {
                                                    prior.focus();
                                                },
                                            }),
                                        ),
                                }),
                            );
                        };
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

    // --- [GEOMETRY]

    static readonly #place = ({ placement, viewport, area, size, edge }: { readonly placement: (typeof Placement)['Type']; readonly viewport: (typeof Size)['Type']; readonly area: (typeof Rect)['Type']; readonly size: (typeof Size)['Type']; readonly edge: { readonly x: number; readonly y: number } }) =>
        Placement.match(placement, {
            Center: () => ({ left: along({ start: area.x, extent: area.width, room: size.width, align: 'center' }), top: along({ start: area.y, extent: area.height, room: size.height, align: 'center' }) }),
            Edge: ({ side, align }) => {
                const inner = { x: area.x + edge.x, y: area.y + edge.y, width: area.width - 2 * edge.x, height: area.height - 2 * edge.y };
                const across = { left: along({ start: inner.x, extent: inner.width, room: size.width, align }), top: along({ start: inner.y, extent: inner.height, room: size.height, align }) };
                return Match.value(side).pipe(
                    Match.when('top', () => ({ left: across.left, top: inner.y })),
                    Match.when('bottom', () => ({ left: across.left, top: Math.max(0, inner.y + inner.height - size.height) })),
                    Match.when('left', () => ({ left: inner.x, top: across.top })),
                    Match.orElse(() => ({ left: Math.max(0, inner.x + inner.width - size.width), top: across.top })),
                );
            },
            Anchored: ({ anchor, align }) => {
                const below = viewport.height - anchor.y - anchor.height;
                const opens = below >= size.height || below >= anchor.y;
                return {
                    left: Number.clamp(along({ start: anchor.x, extent: anchor.width, room: size.width, align }), { minimum: 0, maximum: Math.max(0, viewport.width - size.width) }),
                    top: opens ? anchor.y + anchor.height : Math.max(0, anchor.y - size.height),
                    maxHeight: Math.max(below, anchor.y),
                };
            },
        });

    // --- [COMPOSITION]

    static readonly Host = OpenTui.component({
        name: 'Overlay',
        model: Schema.Struct({ sizes: Schema.Record(Schema.String, Size) }),
        message: Message,
        reads: { theme: Theme.shared, layers: Overlay.shared.layers, viewport: Overlay.shared.viewport, insets: Overlay.#insets },
    }).make({
        init: () => ({ sizes: {} }),
        update: ($, message) =>
            Message.match(message, {
                Settled: ({ id, value }) => $.run(Settle.make({ outcome: Outcome.cases.Answered.make({ id, value }) })),
                Dismissed: ({ id }) => $.run(Settle.make({ outcome: Outcome.cases.Dismissed.make({ id }) })),
                Measured: ({ id, size }) => $.evolve({ sizes: Record.filter(Record.set($.model.sizes, String(id), size), (_, key) => $.reads.layers.some((held) => String(held.id) === key)) }),
            }),
        view: (h, model) => {
            const { theme, layers, viewport, insets } = h.reads;
            const first = Array.findFirstIndex(layers, ({ kind }) => Kind.guards.Modal(kind));
            const edge = theme.space('inset');
            return h.box.style({ position: 'absolute', top: 0, left: 0, ...Option.getOrUndefined(viewport) }).children(
                Option.match(viewport, {
                    onNone: () => [],
                    onSome: (bounds) => {
                        const area = { x: insets.left, y: insets.top, width: Math.max(0, bounds.width - insets.left - insets.right), height: Math.max(0, bounds.height - insets.top - insets.bottom) };
                        return layers.map((entry, index) => {
                            const ground = Theme.elevation(index + 1);
                            const frame = h.box
                                .style({
                                    ...Option.fromUndefinedOr(entry.frame).pipe(Option.match({ onNone: () => ({}), onSome: (spec) => ({ ...theme.frame({ ...spec, ground, focused: Kind.guards.Modal(entry.kind) }), ...theme.inset('inset') }) })),
                                    ...theme.bounds(area),
                                    flexDirection: 'column',
                                })
                                .children(entry.draw(h, ground));
                            const placed = h.box
                                .key(String(entry.id))
                                .onMount(Overlay.measure().pipe(Mount.map(({ width, height }) => Message.Measured({ id: entry.id, size: { width, height } }))))
                                .style({
                                    position: 'absolute',
                                    ...Overlay.#place({ placement: entry.placement, viewport: bounds, area, size: Option.getOrElse(Record.get(model.sizes, String(entry.id)), () => ({ width: 0, height: 0 })), edge }),
                                })
                                .children(frame);
                            const backdrop = (paint: boolean) =>
                                h.box
                                    .style({
                                        position: 'absolute',
                                        top: 0,
                                        left: 0,
                                        ...bounds,
                                        ...(paint
                                            ? theme.scrim().pipe(
                                                  Option.filter(() => Option.contains(first, index)),
                                                  Option.match({ onNone: () => ({}), onSome: (backgroundColor) => ({ backgroundColor }) }),
                                              )
                                            : {}),
                                    })
                                    .on('mousedown', () => Message.Dismissed({ id: entry.id }), { preventDefault: true });
                            return Kind.match(entry.kind, {
                                Modal: () =>
                                    h.box
                                        .key(String(entry.id))
                                        .onMount(Overlay.#trap({ id: entry.id }))
                                        .style({
                                            position: 'absolute',
                                            top: 0,
                                            left: 0,
                                            ...bounds,
                                            flexDirection: 'column',
                                            paddingLeft: edge.x + insets.left,
                                            paddingRight: edge.x + insets.right,
                                            paddingTop: edge.y + insets.top,
                                            paddingBottom: edge.y + insets.bottom,
                                            ...flow(entry.placement),
                                        })
                                        .children(backdrop(true), Placement.match(entry.placement, { Center: () => frame, Edge: () => frame, Anchored: () => placed })),
                                Popover: () =>
                                    h.box
                                        .key(String(entry.id))
                                        .style({ position: 'absolute', top: 0, left: 0, ...bounds })
                                        .children(backdrop(false), placed),
                                Notification: () => placed,
                            });
                        });
                    },
                }),
            );
        },
    });
}

class Settle extends Command.Service<Settle>()('@rasm/tui/Overlay/Settle', { args: { outcome: Outcome } }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
