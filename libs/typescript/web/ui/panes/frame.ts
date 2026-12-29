import { translate } from '@rasm/intl/translate';
import { Move } from '@rasm/web-interaction/pointer/move';
import { SynchronousStream } from '@rasm/web-interaction/synchronous-stream';
import { LayoutTransition } from '@rasm/web-motion/layout-transition';
import { Clock, Effect, Option, type Record, Schema, Stream } from 'effect';
import { Command, Component, Mount, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import { DirectionProvider, ListNavigation } from 'effect/ui/kit';
import { Localized } from '#/localized';
import { SplitTree } from '#/panes/split-tree';

// --- [VALUES] --------------------------------------------------------------------------

const text = translate('en', { divider: ({ first, second }: { readonly first: string; readonly second: string }) => `Divider between ${first} and ${second}` }, { ar: { divider: ({ first, second }) => `الفاصل بين ${first} و${second}` }, fa: { divider: ({ first, second }) => `جداکنندهٔ ${first} و ${second}` } });

const defaultSize = { width: 100, height: 100 };

const lastFocusedAttribute = 'data-last-focused';

const Pane = Html.ref('PanesPane', 'section');

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ tree: SplitTree, limits: Schema.Record(Schema.String, SplitTree.Limit), active: Schema.NullOr(Schema.String), selectedTab: Schema.optional(Schema.NullOr(Schema.String)), step: Schema.optional(Schema.Finite), isUncontrolled: Schema.optional(Schema.Boolean) });

const Model = Schema.Struct({ size: Schema.NullOr(Schema.Struct({ width: Schema.Finite, height: Schema.Finite })), rtl: Schema.Boolean, drag: Schema.NullOr(Schema.Struct({ divider: Schema.String, delta: Schema.Finite })), localTree: Schema.NullOr(SplitTree) });

const Changes = Schema.Array(SplitTree.Change);

const Message = UiSchema.TaggedEnum({
    Measured: { width: Schema.Finite, height: Schema.Finite, rtl: Schema.Boolean },
    Dragged: { divider: Schema.String, axis: SplitTree.Axis, event: Move.Event },
    Stepped: { divider: Schema.String, fraction: Schema.Finite },
    Toggled: { divider: Schema.String },
    Equalized: { divider: Schema.String },
    Timed: { changes: Changes, divider: Schema.String, time: Schema.Finite },
    Focused: { pane: Schema.String },
    ChangedActive: { pane: Schema.String, movesFocus: Schema.Boolean },
});

const Events = UiSchema.TaggedEnum({ Resized: { changes: Changes, divider: Schema.String, time: Schema.Finite }, Equalized: { divider: Schema.String }, Activated: { pane: Schema.String } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const percent = (length: number, total: number): string => `${total === 0 ? 0 : (length / total) * 100}%`;

const getTree = ({ tree, isUncontrolled }: typeof Props.Type, { localTree }: typeof Model.Type): SplitTree => (isUncontrolled === true && localTree?.hasSameLayout(tree) === true ? localTree : tree);

const arrangeTree = (props: typeof Props.Type, model: typeof Model.Type, tree = getTree(props, model)) => (model.size === null ? tree.arrange(defaultSize) : tree.arrange({ ...model.size, divider: 1, limits: props.limits }));

const Measure = Mount.makeStream('PanesMeasure', {}, (node: HTMLElement) =>
    SynchronousStream.merge([
        LayoutTransition.stream(node, { size: 'clip', when: ':not([data-resizing], [data-unmeasured])' }),
        Stream.map(HtmlMount.size(node), ({ width, height }) => Message.Measured({ width, height, rtl: node.matches(':dir(rtl)') })),
        Stream.fromEventListener<FocusEvent>(node, 'focusin').pipe(
            Stream.mapEffect(({ target }) =>
                Effect.sync(() => {
                    const element = target instanceof Element ? target : undefined;
                    const pane = element?.closest('[data-pane]');
                    pane?.querySelectorAll(`[${lastFocusedAttribute}]`).forEach((previous) => previous.removeAttribute(lastFocusedAttribute));
                    element?.toggleAttribute(lastFocusedAttribute, pane !== null && pane !== element);
                }),
            ),
            Stream.drain,
        ),
    ]),
);

const ReadTime = Command.make('PanesReadTime', { args: { changes: Changes, divider: Schema.String } }, ({ changes, divider }) => Effect.map(Clock.currentTimeMillis, (time) => Message.Timed({ changes, divider, time })));

const focusPane = (node: HTMLElement, movesFocus: boolean): void => {
    const { activeElement, body } = node.ownerDocument;
    const tab = node.querySelector<HTMLElement>('[role=tab][aria-selected=true]');
    const previous = movesFocus ? node.querySelector<HTMLElement>(`[${lastFocusedAttribute}]`) : null;
    const canFocus = !node.contains(activeElement) && (movesFocus || activeElement === body);
    node.scrollIntoView({ block: 'nearest', inline: 'nearest' });
    tab?.scrollIntoView({ block: 'nearest', inline: 'nearest' });
    (canFocus ? [previous ?? tab ?? node] : []).forEach((element) => {
        element.focus({ preventScroll: true });
    });
};

const FocusPane = Command.make('PanesFocus', { args: { pane: Schema.String, movesFocus: Schema.Boolean } }, ({ pane, movesFocus }) =>
    Renderer.Refs.use((refs) => refs.lookup(Pane.at(pane))).pipe(Effect.map(Option.filter((node) => node instanceof HTMLElement)), Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: (node) => Effect.sync(() => focusPane(node, movesFocus)) })), Effect.as(Component.noop)),
);

const PanesFrame = Html.component({ name: 'Panes', props: Props, model: Model, message: Message, events: Events, reads: { ...Localized.reads, direction: { provider: DirectionProvider, optional: true } } }).make({
    init: () => ({ size: null, rtl: false, drag: null, localTree: null }),
    onPropsChange: ({ active, selectedTab }, previous) => (active === null || (active === previous.active && selectedTab === previous.selectedTab) ? undefined : Message.ChangedActive({ pane: active, movesFocus: active !== previous.active })),
    update: {
        Measured: ($, { rtl, ...size }) => $.evolve({ size, rtl }),
        Dragged: ($, { divider, axis, event }) =>
            Move.Event.matchOrElse(
                event,
                {
                    Started: () => $.evolve({ drag: { divider, delta: 0 } }),
                    Moved: ({ offset }) => $.evolve({ drag: { divider, delta: offset[axis] } }),
                    Ended: ({ offset }) => $.evolve({ drag: null }).run(ReadTime.make({ divider, changes: arrangeTree($.props, $.model).drag(divider, offset[axis]) })),
                    Cancelled: () => $.evolve({ drag: null }),
                },
                () => $.model,
            ),
        Stepped: ($, { divider, fraction }) => $.set($.model).run(ReadTime.make({ divider, changes: arrangeTree($.props, $.model).step(divider, fraction) })),
        Toggled: ($, { divider }) => $.set($.model).run(ReadTime.make({ divider, changes: arrangeTree($.props, $.model).toggle(divider) })),
        Timed: ($, { changes, divider, time }) => (changes.length === 0 ? $.model : $.evolve({ localTree: getTree($.props, $.model).resize(changes) }).emit(Events.Resized({ changes, divider, time }))),
        Equalized: ($, { divider }) => $.evolve({ localTree: getTree($.props, $.model).equalize(divider) }).emit(Events.Equalized({ divider })),
        Focused: ($, { pane }) => (pane === $.props.active ? $.model : $.set($.model).emit(Events.Activated({ pane }))),
        ChangedActive: ($, change) => $.set($.model).run(FocusPane.make(change)),
    },
    parts: (p, model) => {
        const { props } = p;
        const messages = text(p.reads.locale);
        const { active, step = 0.05 } = props;
        const { width, height } = model.size ?? defaultSize;
        const rtl = p.reads.direction === undefined ? model.rtl : p.reads.direction.direction === 'rtl';
        const restingLayout = arrangeTree(props, model);
        const layout = model.drag === null ? restingLayout : arrangeTree(props, model, getTree(props, model).resize(restingLayout.drag(model.drag.divider, model.drag.delta)));
        const { dividers, frames } = layout;
        const frameStyle = (frame: (typeof dividers)[number]['frame']) => ({ insetInlineStart: percent(frame.x, width), insetBlockStart: percent(frame.y, height), inlineSize: percent(frame.width, width), blockSize: percent(frame.height, height) });
        return {
            dividers,
            panes: [...frames.keys()],
            root: p.part('div', (b) => b.attrs({ 'data-resizing': model.drag === null ? undefined : '', 'data-unmeasured': model.size === null ? '' : undefined }).onMount(Measure({}))),
            pane: p.part('section', (b, pane: string) => {
                const frame = frames.get(pane) ?? { x: 0, y: 0, width: 0, height: 0 };
                const isHidden = frame.width <= 0 || frame.height <= 0;
                return b
                    .ref(Pane.at(pane))
                    .attrs({ id: p.id('pane', pane), tabindex: '-1', 'data-pane': pane, 'data-active': pane === active ? '' : undefined, inert: isHidden ? '' : undefined, 'data-hidden': isHidden ? '' : undefined })
                    .style(frameStyle(frame))
                    .on('focusin', Message.Focused({ pane }));
            }),
            divider: p.part('div', (b, { divider, axis, frame, collapsed, panes, aria }: (typeof dividers)[number], titles: (ids: readonly string[]) => string) => {
                const { next, previous } = ListNavigation.arrowKeys(axis === 'inline' ? 'horizontal' : 'vertical', rtl);
                const steps: Record.ReadonlyRecord<string, number> = { [next]: step, [previous]: -step, Home: -1, End: 1 };
                const onKeyDown = ({ key, shift, ctrl, alt, meta, composing }: Html.KeyPayload) => {
                    const fraction = steps[key];
                    const stepMessage = fraction === undefined ? undefined : Message.Stepped({ divider, fraction: shift && Math.abs(fraction) < 1 ? fraction * 4 : fraction });
                    const message = key === 'Enter' ? Message.Toggled({ divider }) : stepMessage;
                    return composing || ctrl || alt || meta ? undefined : message;
                };
                return b
                    .attrs({
                        role: 'separator',
                        'aria-label': messages.divider({ first: titles(panes.first), second: titles(panes.second) }),
                        tabindex: '0',
                        'data-axis': axis,
                        'data-collapsed': collapsed,
                        'data-moving': model.drag?.divider === divider ? '' : undefined,
                        'aria-orientation': axis === 'inline' ? 'vertical' : 'horizontal',
                        'aria-controls': panes.first.map((pane) => p.id('pane', pane)).join(' '),
                        ...aria,
                    })
                    .style(frameStyle(frame))
                    .onMount(Move({ axis }).pipe(Mount.map((event) => Message.Dragged({ divider, axis, event }))))
                    .on('dblclick', Message.Equalized({ divider }))
                    .on('keydown', onKeyDown, { preventDefault: true });
            }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanesFrame };
