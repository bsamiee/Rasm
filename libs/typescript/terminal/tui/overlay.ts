import { OpenTui, OpenTuiSubscription } from '@effect/ui-opentui';
import { type BaseRenderable, type BoxRenderable, CliRenderEvents, type Renderable } from '@opentui/core';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Context, Deferred, Effect, Layer, Number, Option, Order, Predicate, type Record, Ref, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, Component, Mount, UiAtom, UiSchema, type View } from 'effect/ui';
import { Positioning } from 'effect/ui/kit';
import { eventTarget } from '#/event-target';
import { TuiKeymap } from '#/keymap';
import { TuiTheme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const ALIGNMENTS = { start: { at: 0, flex: 'flex-start' }, center: { at: 0.5, flex: 'center' }, end: { at: 1, flex: 'flex-end' } } as const satisfies Record.ReadonlyRecord<Positioning.Align, { readonly at: number; readonly flex: string }>;

const EXTENTS = { top: 'height', bottom: 'height', left: 'width', right: 'width' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Services = TuiKeymap | AtomRegistry.AtomRegistry;

const Size = Schema.Struct(Struct.pick(Positioning.Rect.fields, ['width', 'height']));

const Placement = Schema.TaggedUnion({
    Aligned: Struct.Record(['horizontal', 'vertical'], Positioning.Align.pipe(Schema.withConstructorDefault(Effect.succeed('center')))),
    Anchored: { anchor: Positioning.Rect, ...Struct.pick(Positioning.PositionerFields, ['side', 'align', 'sideOffset', 'alignOffset', 'collisionAvoidance', 'collisionPadding', 'sticky']) },
});

const Presentation = Schema.Struct({ kind: Schema.optional(Schema.Literals(['dialog', 'popover', 'toast'])), placement: Schema.optional(Placement) });

const Reason = Schema.Literals(['escape-key', 'outside-press']);

const Answer = Schema.declare((value): value is Effect.Effect<unknown> => Effect.isEffect(value));

const Message = UiSchema.TaggedEnum({ Answered: { answer: Answer }, Measured: { size: Size } });

interface Entry {
    readonly kind: NonNullable<(typeof Presentation)['Type']['kind']>;
    readonly placement: (typeof Placement)['Type'];
    readonly id: number;
    readonly box?: (Omit<NonNullable<Parameters<TuiTheme['box']>[0]>, 'focused'> & { readonly wide?: boolean | undefined }) | undefined;
    readonly close: ((reason: (typeof Reason)['Type']) => (typeof Answer)['Type']) | undefined;
    readonly draw: (h: OpenTui.H<(typeof Message)['Type']>) => View.Child<(typeof Message)['Type'], Services>;
}

interface Request<A, P, E, R> extends Schema.Struct.Type<typeof Presentation.fields>, Pick<Entry, 'box'> {
    readonly content: Component.Mountable<P, E, Services>;
    readonly props: P;
    readonly resolve: (event: E) => Option.Option<A>;
    readonly close?: ((reason: (typeof Reason)['Type']) => Effect.Effect<Option.Option<A>, never, R>) | undefined;
}

interface Reservation {
    readonly node: BoxRenderable;
    readonly side: keyof typeof EXTENTS;
    readonly extent: number;
}

declare module 'effect/ui/Command' {
    interface FrameworkServices {
        readonly Overlay: TuiOverlay;
    }
}

const make = Effect.fnUntraced(function* ({ size, focused }: { readonly size: (typeof Size)['Type']; readonly focused: () => Renderable | null }) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const host = yield* OpenTui.Host;
    const events = yield* OpenTuiSubscription.GlobalEvents;
    const counter = yield* Ref.make(0);
    const restack = (change: (stack: readonly Entry[]) => readonly Entry[]) => {
        registry.update(TuiOverlay.stack, change);
        const top = Array.findLast(registry.get(TuiOverlay.stack), ({ kind }) => kind === 'dialog');
        registry.set(TuiKeymap.floor, Option.match(top, { onNone: () => 0, onSome: ({ id }) => id }));
    };
    registry.set(TuiOverlay.viewport, size);
    yield* Effect.acquireRelease(
        Effect.sync(() => events.listen('resize', ({ width, height }) => registry.set(TuiOverlay.viewport, { width, height }))),
        (detach) => Effect.sync(detach),
    );
    return {
        open: Effect.fnUntraced(function* <A, P, E, R = never>({ content, props, resolve, close, kind = 'dialog', placement = Placement.cases.Aligned.make({}), box }: Request<A, P, E, R>) {
            const context = yield* Effect.context<R>();
            const id = yield* Ref.updateAndGet(counter, Number.increment);
            const done = yield* Deferred.make<A>();
            const entry: Entry = {
                id,
                kind,
                placement,
                box,
                close: UndefinedOr.map(close, (request) => (reason) => request(reason).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: (value) => Deferred.succeed(done, value) })), Effect.provideContext(context))),
                draw: (h) =>
                    content(h, {
                        props,
                        onEmit: (event) =>
                            resolve(event).pipe(
                                Option.map((value) => Message.Answered({ answer: Deferred.succeed(done, value) })),
                                Option.getOrUndefined,
                            ),
                    }),
            };
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    const opener = Array.fromNullishOr(kind === 'dialog' ? focused() : null);
                    opener.forEach((node) => host.blur(node));
                    restack((stack) => Array.sortWith([...stack, entry], (held) => held.kind === 'toast', Order.Boolean));
                    return opener;
                }),
                (opener) =>
                    Effect.sync(() => {
                        restack(Array.filter((held) => held.id !== id));
                        opener.forEach((node) => host.focus(node));
                    }),
            );
            return yield* Deferred.await(done);
        }, Effect.scoped),
    };
});

class TuiOverlay extends Context.Service<TuiOverlay>()('@rasm/tui/overlay/TuiOverlay', { make }) {
    static readonly layer = (options: Parameters<typeof make>[0]) => Layer.effect(TuiOverlay, make(options));

    static readonly Placement = Placement;

    static readonly Presentation = Presentation;

    static readonly stack = Atom.make<readonly Entry[]>([]).pipe(Atom.keepAlive);

    static readonly viewport = Atom.make<(typeof Size)['Type']>({ width: 0, height: 0 }).pipe(Atom.keepAlive);

    static readonly #reserved = Atom.make<readonly Reservation[]>([]).pipe(Atom.keepAlive);

    static readonly area = Atom.make((get): (typeof Positioning.Rect)['Type'] => {
        const { width, height } = get(TuiOverlay.viewport);
        const taken = (side: Reservation['side']) => Number.sumAll(get(TuiOverlay.#reserved).flatMap((held) => (held.side === side ? [held.extent] : [])));
        return { x: taken('left'), y: taken('top'), width: Math.max(0, width - taken('left') - taken('right')), height: Math.max(0, height - taken('top') - taken('bottom')) };
    });

    static readonly shared = { stack: UiAtom.share(TuiOverlay.stack, { name: 'Overlay' }), viewport: UiAtom.share(TuiOverlay.viewport, { name: 'Viewport' }), area: UiAtom.share(TuiOverlay.area, { name: 'Area' }) };

    // --- [MOUNTS]

    static readonly measure = Mount.makeStream('@rasm/tui/Overlay/Measure', {}, (node: BoxRenderable) => {
        const { addEventListener, removeEventListener } = eventTarget(node);
        return Stream.fromEventListener(
            {
                addEventListener: (event, report) => {
                    addEventListener(event, report);
                    report(node);
                },
                removeEventListener,
            },
            'resize',
        ).pipe(Stream.as(node));
    });

    static readonly reserve = Mount.make('@rasm/tui/Overlay/Reserve', { args: { side: Schema.Literals(Struct.keys(EXTENTS)) } }, (node: BoxRenderable, { side }) =>
        AtomRegistry.AtomRegistry.use((registry) => {
            const others = Array.filter<Reservation>((held) => held.node !== node);
            return Mount.run(TuiOverlay.measure, { node, args: {}, send: (box) => Effect.sync(() => registry.update(TuiOverlay.#reserved, (held) => [...others(held), { node, side, extent: box[EXTENTS[side]] }])) }).pipe(
                Effect.ensuring(Effect.sync(() => registry.update(TuiOverlay.#reserved, others))),
                Effect.as(Component.noop),
            );
        }),
    );

    static readonly #trap = Mount.make('@rasm/tui/Overlay/Trap', { args: { id: Schema.Int } }, (node: BoxRenderable, { id }) =>
        Effect.gen(function* () {
            const registry = yield* AtomRegistry.AtomRegistry;
            const layer = (target: BaseRenderable) => {
                const ancestors = Array.unfold<BaseRenderable | null, BaseRenderable>(target, (at) => Option.map(Option.fromNullishOr(at), (held) => [held, held.parent]));
                return (node.parent?.getChildren() ?? []).findIndex((child) => ancestors.some((ancestor) => ancestor === child));
            };
            const beneath = (target: BaseRenderable) => layer(target) < layer(node);
            const reclaim = (target: Renderable | null, previous: Renderable | null) =>
                Array.fromNullishOr(target)
                    .filter((held) => registry.get(TuiKeymap.floor) === id && beneath(held))
                    .forEach((held) => (previous === null || previous.isDestroyed || beneath(previous) ? held.blur() : previous.focus()));
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    node.ctx.on(CliRenderEvents.FOCUSED_RENDERABLE, reclaim);
                    reclaim(node.ctx.currentFocusedRenderable, null);
                }),
                () => Effect.sync(() => node.ctx.off(CliRenderEvents.FOCUSED_RENDERABLE, reclaim)),
            );
            return Component.noop;
        }),
    );

    // --- [HOST]

    static readonly #Panel = Component.provide(
        OpenTui.component({
            name: 'OverlayPanel',
            props: Schema.Struct({ entry: Schema.declare((value): value is Entry => Predicate.hasProperty(value, 'draw')), ground: ColorScheme.Ground, dimmed: Schema.Boolean }),
            model: Size,
            message: Message,
            reads: { ...TuiTheme.reads, ...Struct.pick(TuiOverlay.shared, ['viewport', 'area']) },
        }).make({
            init: () => ({ width: 0, height: 0 }),
            update: ($, message) => Message.match(message, { Measured: ({ size }) => size, Answered: ({ answer }) => $.run(answerOverlay.make({ answer })) }),
            subscriptions: ({ props }) => UndefinedOr.match(props.entry.close, { onUndefined: () => [], onDefined: (close) => [TuiKeymap.subscribe([{ on: 'dismiss', message: Message.Answered({ answer: close('escape-key') }) }], 'fallback')] }),
            view: (h, size) => {
                const { viewport, area } = h.reads;
                const { entry, ground, dimmed } = h.props;
                const { kind, box, close } = entry;
                const theme = TuiTheme.from(h.reads).on(ground);
                const edge = theme.space('inset');
                const inner = { x: area.x + edge.x, y: area.y + edge.y, width: Math.max(0, area.width - 2 * edge.x), height: Math.max(0, area.height - 2 * edge.y) };
                const framed = h.box
                    .style({ ...UndefinedOr.map(box, ({ wide, ...caption }) => ({ ...theme.box({ ...caption, focused: kind === 'dialog' }), ...theme.inset('inset'), width: wide === true ? theme.measure : undefined })), maxWidth: inner.width, maxHeight: inner.height, flexDirection: 'column' })
                    .children(TuiTheme.Surface(h, { props: { ground }, view: () => entry.draw(h) }));
                const placed = Placement.match(entry.placement, {
                    Aligned: ({ horizontal, vertical }) =>
                        h.box
                            .style({
                                position: 'absolute',
                                left: inner.x + Math.floor(inner.width * ALIGNMENTS[horizontal].at),
                                top: inner.y + Math.floor(inner.height * ALIGNMENTS[vertical].at),
                                width: 0,
                                height: 0,
                                flexDirection: 'column',
                                alignItems: ALIGNMENTS[horizontal].flex,
                                justifyContent: ALIGNMENTS[vertical].flex,
                            })
                            .children(framed.style({ position: 'absolute' })),
                    Anchored: ({ anchor, ...options }) => {
                        const boundary = { x: 0, y: 0, ...viewport };
                        const { x, y, availableHeight } = Positioning.place({ anchor, popup: size, arrow: null, boundary, anchorClip: boundary, rtl: false, options: Positioning.resolveOptions({ collisionPadding: 0, ...options }, { side: 'bottom' }) });
                        return h.box
                            .onMount(TuiOverlay.measure().pipe(Mount.map(({ width, height }) => Message.Measured({ size: { width, height } }))))
                            .style({ position: 'absolute', left: x, top: y, maxHeight: availableHeight })
                            .children(framed);
                    },
                });
                const cover = { position: 'absolute', top: 0, left: 0, ...viewport } as const;
                const backdrop = h.box.style({ ...cover, backgroundColor: dimmed ? Option.getOrUndefined(theme.scrim()) : undefined }).on('mousedown', () => UndefinedOr.map(close, (request) => Message.Answered({ answer: request('outside-press') })), { preventDefault: 'always' });
                const layer = h.box.style(cover).children(backdrop, placed);
                return { dialog: layer.onMount(TuiOverlay.#trap({ id: entry.id })), popover: layer, toast: placed }[kind];
            },
        }),
        ({ entry }) => Layer.succeed(TuiKeymap.Scope, entry.kind === 'toast' ? Infinity : entry.id),
    );

    static readonly #Keyboard = Component.define({ name: 'Keyboard', props: Schema.Struct({ press: Schema.declare((value): value is (key: OpenTui.KeyPayload) => boolean => Predicate.isFunction(value)) }), model: Schema.Null, message: Schema.Literal('pressed') }).logic({
        init: () => null,
        update: ($) => $.model,
        subscriptions: ({ props }) => [OpenTuiSubscription.onKeyPress((key) => (props.press(key) ? ('pressed' as const) : undefined), { preventDefault: true })],
    });

    static readonly Root = OpenTui.component({ name: 'Overlay', model: Schema.Null, message: Schema.Never, reads: { stack: TuiOverlay.shared.stack, keyboard: TuiKeymap.shared.keyboard } }).make({
        init: () => null,
        update: ($) => $.model,
        view: (h) => {
            const { stack, keyboard } = h.reads;
            const { literals } = ColorScheme.Raised;
            const first = stack.findIndex(({ kind }) => kind === 'dialog');
            return h.box.style({ position: 'absolute', top: 0, left: 0, zIndex: 2 ** 31 - 1 }).children(
                keyboard !== undefined && TuiOverlay.#Keyboard(h, { props: { press: keyboard } }),
                stack.map((entry, index) => TuiOverlay.#Panel(h, { key: String(entry.id), props: { entry, ground: Array.getUnsafe(literals, Math.min(index, literals.length - 1)), dimmed: index === first } })),
            );
        },
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const answerOverlay = Command.make('@rasm/tui/Overlay/Answer', { args: { answer: Answer } }, ({ answer }) => Effect.as(answer, Component.noop));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiOverlay };
