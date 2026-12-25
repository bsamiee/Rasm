import { OpenTui } from '@effect/ui-opentui';
import { Format } from '@rasm/format/format';
import { Grammar } from '@rasm/search/grammar';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Cause, Effect, Number, Option, Schema, Struct, UndefinedOr } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { type Component, Mount, UiSchema, Virtualizer } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiTheme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const format = new Format({});

// --- [TYPES] ---------------------------------------------------------------------------

const Item = Schema.Struct({ id: Schema.String, label: Schema.String, detail: Schema.optional(Schema.String), cells: Schema.String.pipe(Schema.Array, Schema.optional), disabled: Schema.optional(Schema.Boolean) });

const Props = Schema.Struct({
    items: AsyncResult.Schema({ success: Schema.Array(Item), error: Schema.String }),
    title: Schema.optional(Schema.String),
    empty: Schema.optional(Schema.String),
    focused: Schema.optional(Schema.Boolean),
    framed: Schema.optional(Schema.Boolean),
    multiple: Schema.optional(Schema.Boolean),
    filter: Schema.optional(Schema.Struct({ placeholder: Schema.optional(Schema.String) })),
    columns: Schema.Struct({ title: Schema.String, grow: Schema.optional(Schema.Finite) }).pipe(Schema.Array, Schema.optional),
});

const State = Schema.Struct({ ...Struct.Record(['highlighted', 'offset', 'height'], Schema.Int), query: Schema.String, selected: Schema.Array(Schema.String) });

const Message = UiSchema.TaggedEnum({ Moved: { by: Schema.Int }, Paged: { by: Schema.Int }, Pressed: { index: Schema.Int }, Last: {}, Activated: {}, Toggled: {}, Queried: { query: Schema.String }, Resized: { height: Schema.Int }, Scrolled: { offset: Schema.Int } });

const Event = UiSchema.TaggedEnum({ Highlighted: { item: Item, index: Schema.Int }, Activated: { item: Item, index: Schema.Int }, Selected: { ids: Schema.Array(Schema.String) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const enabled = ({ disabled }: typeof Item.Type) => disabled !== true;

const rank = SearchMatcher.default.rank({ fields: { label: { value: Struct.get('label'), weight: 3 }, detail: { value: ({ detail = '' }: typeof Item.Type) => detail, weight: 1.5 }, cells: { value: ({ cells = [] }) => cells } }, grammar: Grammar.empty });

const results = ({ items }: Pick<typeof Props.Type, 'items'>, { query }: Pick<typeof State.Type, 'query'>) => items.pipe(AsyncResult.value, Option.match({ onNone: Array.empty, onSome: (all) => rank(all, query) }));

const itemAt = (shown: ReturnType<typeof results>, index: number) => Array.get(shown, index).pipe(Option.map(Struct.get('item')));

const scroll = ({ offset, height }: Pick<typeof State.Type, 'offset' | 'height'>, length: number) => Number.clamp(offset, { minimum: 0, maximum: Math.max(0, length - height) });

const reveal = (state: typeof State.Type, length: number) => {
    const highlighted = Number.clamp(state.highlighted, { minimum: 0, maximum: Math.max(0, length - 1) });
    return { ...state, highlighted, offset: scroll({ height: state.height, offset: Virtualizer.alignedStart(highlighted, highlighted + 1, state.offset, state.height, 'nearest') }, length) };
};

const component = OpenTui.component({ name: 'List', props: Props, model: State, message: Message, events: Event, reads: TuiTheme.reads }).make({
    init: () => ({ highlighted: 0, offset: 0, height: 0, query: '', selected: [] }),
    update: ($, message) => {
        const { model, props } = $;
        const shown = results(props, model);
        const current = itemAt(shown, model.highlighted);
        const move = (highlighted: number) => {
            const next = reveal({ ...model, highlighted }, shown.length);
            const reached = Option.filter(itemAt(shown, next.highlighted), () => next.highlighted !== model.highlighted);
            return Option.match(reached, { onNone: () => next, onSome: (item) => $.set(next).emit(Event.Highlighted({ item, index: next.highlighted })) });
        };
        return Message.match(message, {
            Moved: ({ by }) => move(model.highlighted + by),
            Paged: ({ by }) => move(model.highlighted + by * Math.max(1, model.height)),
            Pressed: ({ index }) => move(index),
            Last: () => move(shown.length - 1),
            Activated: () => current.pipe(Option.filter(enabled), Option.match({ onNone: () => model, onSome: (item) => $.emit(Event.Activated({ item, index: model.highlighted })) })),
            Toggled: () =>
                Option.match(current, {
                    onNone: () => model,
                    onSome: ({ id }) => {
                        const selected = model.selected.includes(id) ? model.selected.filter((held) => held !== id) : [...model.selected, id];
                        return $.evolve({ selected }).emit(Event.Selected({ ids: selected }));
                    },
                }),
            Queried: ({ query }) => reveal({ ...model, query, highlighted: 0 }, results(props, { query }).length),
            Resized: ({ height }) => reveal({ ...model, height }, shown.length),
            Scrolled: ({ offset }) => ({ ...model, offset: scroll({ ...model, offset }, shown.length) }),
        });
    },
    subscriptions: ({ props, model }) => [
        props.focused !== false &&
            TuiKeymap.subscribe([
                { on: 'down', message: Message.Moved({ by: 1 }) },
                { on: 'up', message: Message.Moved({ by: -1 }) },
                { on: 'pageDown', message: Message.Paged({ by: 1 }) },
                { on: 'pageUp', message: Message.Paged({ by: -1 }) },
                { on: 'first', message: Message.Pressed({ index: 0 }) },
                { on: 'last', message: Message.Last() },
                { on: 'accept', message: Message.Activated(), title: itemAt(results(props, model), model.highlighted).pipe(Option.filter(enabled), Option.map(Struct.get('label')), Option.getOrUndefined) },
                { on: 'toggle', message: Message.Toggled(), enabled: props.multiple === true },
            ]),
    ],
    view: (h, model) => {
        const theme = TuiTheme.from(h.reads);
        const { items, title, empty, filter, columns, focused = true, framed = true } = h.props;
        const { offset, height } = model;
        const shown = results(h.props, model);
        const selected = new Set(model.selected);
        const line = { ...theme.stack('row', 'item'), paddingX: theme.space('inset').x, flexShrink: 0 };
        const bold = theme.text('secondary', { bold: true });
        const position = shown.length === 0 ? undefined : `${format.number(model.highlighted + 1)}/${format.number(shown.length)}`;
        const withMatches = (content: string, ranges: readonly (readonly [number, number])[], style: OpenTui.TagStyleMap['text']) =>
            h.text.style({ ...style, wrapMode: 'none', truncate: true }).children(SearchMatcher.segments(content, ranges).map(({ matched, text }) => (matched ? h.span.style(theme.text('accent-text', { bold: true, underline: true })).children(text) : text)));
        const cell = (key: string, grow = 1) => h.box.key(key).style({ flexGrow: grow, flexBasis: 0 });
        const rows = shown.slice(offset, offset + height).map(({ item, ranges }, at) => {
            const { box, text } = theme.row({ highlighted: offset + at === model.highlighted, focused });
            const active = selected.has(item.id) ? theme.text('accent-text', { bold: true }) : text;
            const style = enabled(item) ? active : theme.text('disabled');
            const label = withMatches(item.label, ranges('label'), style);
            return h.box
                .key(item.id)
                .style({ ...box, ...line })
                .on('mousedown', Message.Pressed({ index: offset + at }))
                .children(
                    columns === undefined
                        ? [label, item.detail !== undefined && withMatches(item.detail, ranges('detail'), theme.text('muted'))]
                        : columns.map((heading, column) => cell(heading.title, heading.grow).children(UndefinedOr.match(item.cells?.[column], { onUndefined: () => column === 0 && label, onDefined: (content) => withMatches(content, ranges('cells', column), style) }))),
                );
        });
        const caption = (text: string | undefined) => text !== undefined && !framed && h.text.style({ ...bold, flexShrink: 0 }).children(text);
        return h.box.style({ ...(framed && theme.box({ focused, title, bottomTitle: position })), flexDirection: 'column', flexGrow: 1 }).children(
            caption(title),
            filter !== undefined &&
                h.input
                    .style(theme.field())
                    .value(model.query)
                    .placeholder(filter.placeholder ?? null)
                    .focused(focused)
                    .on('input', ({ value }) => Message.Queried({ query: value })),
            columns !== undefined && h.box.style(line).children(columns.map((heading) => cell(heading.title, heading.grow).children(h.text.style(bold).children(heading.title)))),
            items.pipe(AsyncResult.cause, Option.toArray).map((cause) => h.text.style({ ...theme.text('danger-text', { bold: true }), flexShrink: 0 }).children(Cause.pretty(cause))),
            shown.length === 0 && empty !== undefined && h.text.style({ ...theme.text('muted'), flexShrink: 0 }).children(empty),
            shown.length > 0 &&
                h.box.style({ flexDirection: 'row', height: shown.length, flexShrink: 1 }).children(
                    h.box
                        .onMount(TuiOverlay.measure().pipe(Mount.map((node) => Message.Resized({ height: node.height }))))
                        .style({ flexDirection: 'column', flexGrow: 1 })
                        .on('mousescroll', ({ scroll: wheel }) => UndefinedOr.map(wheel, ({ direction, delta }) => Message.Scrolled({ offset: offset + { up: -delta, down: delta, left: 0, right: 0 }[direction] })))
                        .children(rows),
                    shown.length > height &&
                        h.slider
                            .style({ ...theme.slider(), orientation: 'vertical', width: 1, min: 0, max: shown.length - height, viewPortSize: height })
                            .value(offset)
                            .on('change', ({ value }) => Message.Scrolled({ offset: Math.round(value) })),
                ),
            caption(position),
        );
    },
});

const List = Object.assign(component, {
    Item,
    Event,
    open: ({ title, kind, placement, ...props }: Omit<Component.Props<typeof component>, 'focused' | 'framed' | 'multiple'> & typeof TuiOverlay.Presentation.Type): Effect.Effect<Option.Option<typeof Item.Type>, never, TuiOverlay> =>
        TuiOverlay.use((overlay) => overlay.open({ kind, placement, box: { title, wide: true }, content: component, props: { ...props, framed: false }, resolve: (event) => (event._tag === 'Activated' ? Option.some(Option.some(event.item)) : Option.none()), close: Effect.succeedSome(Option.none()) })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { List };
