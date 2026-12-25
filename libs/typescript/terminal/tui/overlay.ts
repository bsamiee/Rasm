import { OpenTui, OpenTuiSubscription } from '@effect/ui-opentui';
import { type BaseRenderable, type BoxRenderable, CliRenderEvents, type Renderable } from '@opentui/core';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Context, Deferred, Effect, Layer, Number, Option, Predicate, type Record, Ref, Schema, Semaphore, Struct, UndefinedOr } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, Component, Mount, UiAtom, UiSchema, type View } from 'effect/ui';
import { Positioning } from 'effect/ui/kit';
import { Keyboard } from '#/keyboard';
import { TuiKeymap } from '#/keymap';
import { TuiScreen } from '#/screen';
import { TuiTheme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const ALIGNMENTS = { start: { share: 0, flex: 'flex-start' }, center: { share: 0.5, flex: 'center' }, end: { share: 1, flex: 'flex-end' } } as const satisfies Record.ReadonlyRecord<Positioning.Align, { readonly share: number; readonly flex: string }>;

const KINDS = { dialog: { modal: true, stacked: true }, popover: { modal: false, stacked: true }, toast: { modal: false, stacked: false } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Services = TuiKeymap | AtomRegistry.AtomRegistry;

const Size = Schema.Struct(Struct.pick(Positioning.Rect.fields, ['width', 'height']));

const Placement = Schema.TaggedUnion({
    Aligned: Struct.Record(['horizontal', 'vertical'], Positioning.Align.pipe(Schema.withConstructorDefault(Effect.succeed('center')))),
    Anchored: { anchor: Positioning.Rect, ...Struct.pick(Positioning.PositionerFields, ['side', 'align', 'sideOffset', 'alignOffset', 'collisionAvoidance', 'collisionPadding', 'sticky']) },
});

const Presentation = Schema.Struct({ kind: Schema.optional(Schema.Literals(Struct.keys(KINDS))), placement: Schema.optional(Placement) });

const Reason = Schema.Literals(['escape-key', 'outside-press']);

const Answer = Schema.declare((value): value is Effect.Effect<unknown> => Effect.isEffect(value));

const Message = UiSchema.TaggedEnum({ Answered: { answer: Answer }, Measured: { size: Size } });

interface Entry {
    readonly kind: keyof typeof KINDS;
    readonly modal: boolean;
    readonly stacked: boolean;
    readonly placement: (typeof Placement)['Type'];
    readonly id: number;
    readonly box?: (Omit<NonNullable<Parameters<TuiTheme['box']>[0]>, 'focused' | 'maxWidth'> & { readonly wide?: boolean | undefined }) | undefined;
    readonly close: ((reason: (typeof Reason)['Type']) => (typeof Answer)['Type']) | undefined;
    readonly draw: (h: OpenTui.H<(typeof Message)['Type']>) => View.Child<(typeof Message)['Type'], Services>;
}

interface Request<A, P, E, R> extends Schema.Struct.Type<typeof Presentation.fields>, Pick<Entry, 'box'> {
    readonly content: Component.Mountable<P, E, Services>;
    readonly props: P;
    readonly resolve: (event: E) => Option.Option<A>;
    readonly close?: ((reason: (typeof Reason)['Type']) => Effect.Effect<Option.Option<A>, never, R>) | undefined;
    readonly lane?: Semaphore.Semaphore | undefined;
}

declare module 'effect/ui/Command' {
    interface FrameworkServices {
        readonly Overlay: TuiOverlay;
    }
}

const stack = Atom.make<readonly Entry[]>([]).pipe(Atom.keepAlive);

const make = Effect.fnUntraced(function* (focused: () => Renderable | null) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const host = yield* OpenTui.Host;
    const counter = yield* Ref.make(0);
    const lanes = new Map<number, Semaphore.Semaphore>();
    const updateStack = (change: (entries: readonly Entry[]) => readonly Entry[]) => {
        registry.update(stack, change);
        registry.set(Keyboard.minimumScope, Option.match(topDialog(registry.get(stack)), { onNone: () => 0, onSome: ({ id }) => id }));
    };
    return {
        open: Effect.fn('TuiOverlay.open')(function* <A, P, E, R = never>({ content, props, resolve, close, kind = 'dialog', placement = Placement.cases.Aligned.make({}), box, lane }: Request<A, P, E, R>) {
            const { modal, stacked } = KINDS[kind];
            const context = yield* Effect.context<R>();
            const asker = yield* Keyboard.Scope;
            const turn = lane ?? lanes.getOrInsertComputed(asker, () => Semaphore.makeUnsafe(1));
            yield* Effect.when(turn.takeScoped(1), Effect.succeed(modal));
            const id = yield* Ref.updateAndGet(counter, Number.increment);
            const done = yield* Deferred.make<A>();
            const entry: Entry = {
                id,
                kind,
                modal,
                stacked,
                placement,
                box,
                close: UndefinedOr.map(close, (request) => (reason) => request(reason).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: (value) => Deferred.succeed(done, value) })), Effect.provideContext(Context.add(context, Keyboard.Scope, id)))),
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
                    const opener = Array.fromNullishOr(modal ? focused() : null);
                    opener.forEach((node) => host.blur(node));
                    updateStack(Array.append(entry));
                    return opener;
                }),
                (opener) =>
                    Effect.sync(() => {
                        lanes.delete(id);
                        updateStack(Array.filter((other) => other.id !== id));
                        opener.forEach((node) => host.focus(node));
                    }),
            );
            return yield* Deferred.await(done);
        }, Effect.scoped),
    };
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const topDialog = Array.findLast<Entry>(({ modal }) => modal);

const answerOverlay = Command.make('@rasm/tui/Overlay/Answer', { args: { answer: Answer } }, ({ answer }) => Effect.as(answer, Component.noop));

const trapFocus = Mount.make('@rasm/tui/Overlay/TrapFocus', { args: { id: Schema.Int } }, (node: BoxRenderable, { id }) =>
    Effect.gen(function* () {
        const registry = yield* AtomRegistry.AtomRegistry;
        const position = (target: BaseRenderable) => {
            const path = TuiScreen.pathToRoot(target);
            return (node.parent?.getChildren() ?? []).findIndex((child) => path.includes(child));
        };
        const beneath = (target: BaseRenderable) => position(target) < position(node);
        const reclaim = (target: Renderable | null, previous: Renderable | null) =>
            Array.fromNullishOr(target)
                .filter((stray) => registry.get(Keyboard.minimumScope) === id && beneath(stray))
                .forEach((stray) => (previous === null || previous.isDestroyed || beneath(previous) ? stray.blur() : previous.focus()));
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

const Panel = Component.provide(
    OpenTui.component({ name: 'OverlayPanel', props: Schema.Struct({ entry: Schema.declare((value): value is Entry => Predicate.hasProperty(value, 'draw')), ground: ColorScheme.Background, focused: Schema.Boolean }), model: Size, message: Message, reads: { ...TuiTheme.reads, ...TuiScreen.shared } }).make({
        init: () => ({ width: 0, height: 0 }),
        update: ($, message) => Message.match(message, { Measured: ({ size }) => size, Answered: ({ answer }) => $.run(answerOverlay.make({ answer })) }),
        subscriptions: ({ props }) => [UndefinedOr.map(props.entry.close, (close) => TuiKeymap.subscribe([{ on: 'dismiss', message: Message.Answered({ answer: close('escape-key') }) }], 'fallback'))],
        view: (h, size) => {
            const { viewport, safeArea } = h.reads;
            const { entry, ground, focused } = h.props;
            const theme = TuiTheme.from(h.reads).on(ground);
            const inner = theme.bounds(safeArea);
            const maxWidth = Math.min(theme.measure, inner.width);
            const boxStyle = UndefinedOr.match(entry.box, { onUndefined: () => ({ maxWidth: inner.width }), onDefined: ({ wide, ...caption }) => ({ ...theme.box({ ...caption, focused, maxWidth }), ...theme.inset('inset'), width: wide === true ? maxWidth : undefined }) });
            const content = h.box.style({ ...boxStyle, maxHeight: inner.height, flexDirection: 'column' }).children(TuiTheme.Surface(h, { props: { ground }, view: () => entry.draw(h) }));
            const placedView = Placement.match(entry.placement, {
                Aligned: ({ horizontal, vertical }) =>
                    h.box
                        .style({ position: 'absolute', left: inner.x, top: inner.y + Math.floor(inner.height * ALIGNMENTS[vertical].share), width: inner.width, height: 0, flexDirection: 'column', alignItems: ALIGNMENTS[horizontal].flex, justifyContent: ALIGNMENTS[vertical].flex })
                        .children(content.style({ position: 'absolute' })),
                Anchored: ({ anchor, ...options }) => {
                    const boundary = { x: 0, y: 0, ...viewport };
                    const { x, y, availableHeight } = Positioning.place({ anchor, popup: size, arrow: null, boundary, anchorClip: boundary, rtl: false, options: Positioning.resolveOptions({ collisionPadding: 0, ...options }, { side: 'bottom' }) });
                    return h.box
                        .onMount(TuiScreen.measure().pipe(Mount.map(({ width, height }) => Message.Measured({ size: { width, height } }))))
                        .style({ position: 'absolute', left: x, top: y, maxHeight: availableHeight })
                        .children(content);
                },
            });
            return entry.modal
                ? h.box
                      .style({ position: 'absolute', top: 0, left: 0 })
                      .onMount(trapFocus({ id: entry.id }))
                      .children(placedView)
                : placedView;
        },
    }),
    ({ entry }) => Layer.succeed(Keyboard.Scope, entry.stacked ? entry.id : Infinity),
);

const KeyPresses = Component.define({ name: 'KeyPresses', props: Schema.Struct({ press: Schema.declare((value): value is (key: OpenTui.KeyPayload) => boolean => Predicate.isFunction(value)) }), model: Schema.Null, message: Schema.Literal('pressed') }).logic({
    init: () => null,
    update: ($) => $.model,
    subscriptions: ({ props }) => [OpenTuiSubscription.onKeyPress((key) => (props.press(key) ? ('pressed' as const) : undefined), { preventDefault: true })],
});

class TuiOverlay extends Context.Service<TuiOverlay, Effect.Success<ReturnType<typeof make>>>()('@rasm/tui/overlay/TuiOverlay') {
    static readonly layer = (focused: () => Renderable | null) => Layer.effect(TuiOverlay, make(focused));

    static readonly shared = {
        entries: UiAtom.share(
            Atom.make((get) => get(stack).flatMap(({ id, kind, stacked }) => (stacked ? [{ id, kind }] : []))),
            { name: 'Overlays' },
        ),
    };

    static readonly Placement = Placement;

    static readonly Presentation = Presentation;

    static readonly Root = OpenTui.component({ name: 'Overlay', model: Schema.Null, message: Message.cases.Answered, reads: { ...TuiTheme.reads, viewport: TuiScreen.shared.viewport, stack: UiAtom.share(stack, { name: 'OverlayStack' }), press: UiAtom.share(Keyboard.press, { name: 'KeyPress' }) } }).make({
        init: () => null,
        update: ($, answered) => $.run(answerOverlay.make(Struct.pick(answered, ['answer']))),
        view: (h) => {
            const { press, stack: entries, viewport } = h.reads;
            const { literals } = ColorScheme.ElevatedBackground;
            const top = topDialog(entries);
            const layers = entries.filter(({ stacked }) => stacked);
            const beneath = layers.filter(({ id }) => Option.exists(top, (dialog) => id < dialog.id));
            const panel = (entry: Entry) => Panel(h, { key: String(entry.id), props: { entry, ground: Array.getUnsafe(literals, Number.clamp(layers.indexOf(entry), { minimum: 0, maximum: literals.length - 1 })), focused: Option.contains(top, entry) } });
            const cover = ({ close, kind, modal }: Entry) =>
                h.box
                    .key(kind)
                    .style({ position: 'absolute', top: 0, left: 0, ...viewport, backgroundColor: modal ? Option.getOrUndefined(TuiTheme.from(h.reads).scrim()) : undefined })
                    .props({ clicks: true, through: !modal })
                    .on('mouseup', () => UndefinedOr.map(close, (request) => Message.Answered({ answer: request('outside-press') })));
            return h.box.style({ position: 'absolute', top: 0, left: 0, zIndex: 2 ** 31 - 1 }).children(
                press !== undefined && KeyPresses(h, { props: { press } }),
                beneath.map(panel),
                Option.toArray(top).map(cover),
                layers
                    .slice(beneath.length)
                    .filter(({ close, modal }) => !modal && close !== undefined)
                    .slice(-1)
                    .map(cover),
                entries.filter(({ stacked }) => !stacked).map(panel),
                layers.slice(beneath.length).map(panel),
            );
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiOverlay };
