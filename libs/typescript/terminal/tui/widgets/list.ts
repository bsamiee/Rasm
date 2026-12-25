import { OpenTui, OpenTuiCommand } from '@effect/ui-opentui';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Cause, Function, Number, Option, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, Mount, Subscription, UiSchema, Virtualizer } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiScreen } from '#/screen';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

const Item = Schema.Struct({ id: Schema.String, label: Schema.String, detail: Schema.optional(Schema.String), cells: Schema.String.pipe(Schema.Array, Schema.optional), keywords: Schema.String.pipe(Schema.Array, Schema.optional), ...Struct.Record(['checked', 'disabled'], Schema.optional(Schema.Boolean)) });

const State = Schema.Struct({ highlighted: Schema.optional(Schema.String), query: Schema.optional(Schema.String), selected: Schema.String.pipe(Schema.Array, Schema.optional) });

const Props = Schema.Struct({
    items: Schema.Union([Schema.Array(Item), AsyncResult.Schema({ success: Schema.Array(Item), error: Schema.String })]),
    ...Struct.Record(['title', 'empty', 'loading'], Schema.optional(Schema.String)),
    ...Struct.Record(['focused', 'framed', 'multiple', 'singleClickActivate'], Schema.optional(Schema.Boolean)),
    filter: Schema.optional(Schema.Struct({ placeholder: Schema.optional(Schema.String), ranked: Schema.optional(Schema.Boolean) })),
    columns: Schema.Struct({ title: Schema.String, grow: Schema.optional(Schema.Finite) }).pipe(Schema.Array, Schema.optional),
    ...Struct.Record(['initial', 'state'], Schema.optional(State)),
});

const Model = Schema.Struct({ ...State.fields, ...Struct.Record(['index', 'offset', 'height'], Schema.Int) });

const Message = UiSchema.TaggedEnum({
    Moved: { rows: Schema.Int },
    Paged: { pages: Schema.Int },
    Pressed: { index: Schema.Int },
    Jumped: { index: Schema.Int },
    Activated: {},
    Toggled: {},
    Copied: {},
    Highlighted: {},
    Queried: { query: Schema.String },
    Resized: { height: Schema.Int },
    Scrolled: { offset: Schema.Int },
});

const Event = UiSchema.TaggedEnum({ Highlighted: { item: Schema.UndefinedOr(Item), index: Schema.Int }, Activated: { item: Item, index: Schema.Int }, Selected: { ids: Schema.Array(Schema.String) }, Queried: { query: Schema.String } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isEnabled = ({ disabled }: typeof Item.Type) => disabled !== true;

const rank = SearchMatcher.default.rank({ fields: { label: { value: Struct.get('label'), weight: 3 }, detail: { value: ({ detail = '' }: typeof Item.Type) => detail, weight: 1.5 }, cells: { value: ({ cells = [] }) => cells }, keywords: { value: ({ keywords = [] }) => keywords } }, grammar: {} });

const isMarked = Function.memoize((items: readonly (typeof Item.Type)[]) => items.some(({ checked, disabled }) => checked === true || disabled === true));

const shownBy = ({ items, filter, state }: typeof Props.Type, model: typeof Model.Type) => {
    const result = AsyncResult.isAsyncResult(items) ? items : AsyncResult.success(items);
    const all = Option.getOrElse(AsyncResult.value(result), Array.empty<typeof Item.Type>);
    const { highlighted, query = '', selected = [] } = { ...model, ...state };
    const rows = rank(all, filter?.ranked === false ? '' : query);
    const last = Math.max(0, rows.length - 1);
    const position = highlighted === undefined ? -1 : rows.findIndex(({ item }) => item.id === highlighted);
    const index = Number.clamp(position === -1 ? model.index : position, { minimum: 0, maximum: last });
    const clampOffset = (offset: number) => Number.clamp(offset, { minimum: 0, maximum: Math.max(0, rows.length - model.height) });
    const offset = clampOffset(model.offset + index - model.index);
    const highlightedItem = Option.map(Array.get(rows, index), Struct.get('item'));
    const moveTo = (target: number) => {
        const next = Number.clamp(target, { minimum: 0, maximum: last });
        return { ...model, highlighted: rows[next]?.item.id, index: next, offset: clampOffset(Virtualizer.alignedStart(next, next + 1, offset, model.height, 'nearest')) };
    };
    return { all, index, highlightedItem, result, moveTo, offset, query, rows, clampOffset, selected };
};

const TuiList = OpenTui.component({ name: 'List', props: Props, model: Model, message: Message, events: Event, reads: TuiTheme.reads }).make({
    init: ({ props }) => ({ ...props.initial, index: 0, offset: 0, height: 0 }),
    update: ($, message) => {
        const { model, props } = $;
        const { all, index, highlightedItem, moveTo, offset, query: currentQuery, rows, clampOffset, selected } = shownBy(props, model);
        const { highlighted } = props.state ?? {};
        const go = (target: number) => {
            const next = moveTo(target);
            const item = rows[next.index]?.item;
            return highlighted === undefined || highlighted === item?.id ? $.set(next) : $.set(next).emit(Event.Highlighted({ item, index: next.index }));
        };
        const choose = (target: number, toggles: boolean) => {
            const step = go(target);
            return Option.match(
                Option.filter(Array.get(rows, target), ({ item }) => isEnabled(item)),
                {
                    onNone: () => step,
                    onSome: ({ item }) => {
                        const ids = selected.includes(item.id) ? selected.filter((id) => id !== item.id) : [...selected, item.id];
                        return toggles ? step.evolve({ selected: ids }).emit(Event.Selected({ ids })) : step.emit(Event.Activated({ item, index: target }));
                    },
                },
            );
        };
        return Message.match(message, {
            Moved: ({ rows: distance }) => go(index + distance),
            Paged: ({ pages }) => go(index + pages * Math.max(1, model.height)),
            Jumped: ({ index: target }) => go(target),
            Pressed: ({ index: target }) => (props.singleClickActivate === true || target === index ? choose(target, props.multiple === true) : go(target)),
            Activated: () => choose(index, false),
            Toggled: () => choose(index, true),
            Copied: () => {
                const items = Array.isReadonlyArrayNonEmpty(selected) ? all.filter(({ id }) => selected.includes(id)) : Option.toArray(highlightedItem);
                return $.run(OpenTuiCommand.WriteClipboardText.make({ text: items.map(({ label, cells }) => (cells ?? [label]).join('\t')).join('\n') }).pipe(Command.asNoop));
            },
            Highlighted: () => {
                const item = Option.getOrUndefined(highlightedItem);
                const step = $.set({ ...moveTo(index), offset });
                return highlighted !== undefined && highlighted === item?.id ? step : step.emit(Event.Highlighted({ item, index }));
            },
            Queried: ({ query }) => (query === currentQuery ? model : $.set(shownBy(props, { ...model, query, index: 0, offset: 0 }).moveTo(0)).emit(Event.Queried({ query }))),
            Resized: ({ height }) => shownBy(props, { ...model, height }).moveTo(index),
            Scrolled: ({ offset: target }) => ({ ...moveTo(index), offset: clampOffset(target) }),
        });
    },
    subscriptions: ({ props, model }) => {
        const { index, highlightedItem, rows } = shownBy(props, model);
        return [
            Subscription.make('@rasm/tui/List/Highlighted', Option.match(highlightedItem, { onNone: () => null, onSome: ({ id }) => [id, index] }), () => Stream.succeed(Message.Highlighted())),
            props.focused !== false &&
                TuiKeymap.subscribe([
                    { on: 'down', message: Message.Moved({ rows: 1 }) },
                    { on: 'up', message: Message.Moved({ rows: -1 }) },
                    { on: 'pageDown', message: Message.Paged({ pages: 1 }) },
                    { on: 'pageUp', message: Message.Paged({ pages: -1 }) },
                    { on: 'first', message: Message.Jumped({ index: 0 }) },
                    { on: 'last', message: Message.Jumped({ index: rows.length - 1 }) },
                    { on: 'accept', message: Message.Activated(), title: Option.getOrUndefined(Option.map(Option.filter(highlightedItem, isEnabled), Struct.get('label'))) },
                    { on: 'toggle', message: Message.Toggled(), enabled: props.multiple === true && Option.exists(Array.get(rows, index), ({ item }) => isEnabled(item)) },
                    { on: 'copy', message: Message.Copied(), enabled: Option.isSome(highlightedItem) },
                ]),
        ];
    },
    view: (h, model) => {
        const theme = TuiTheme.from(h.reads);
        const { title, empty, loading, filter, columns, multiple, focused = true, framed = true } = h.props;
        const { height } = model;
        const { all, index, result, offset, query, rows, selected } = shownBy(h.props, model);
        const isLoaded = AsyncResult.isSuccess(result) && !result.waiting;
        const hasMarks = multiple === true || isMarked(all);
        const line = { ...theme.stack('row', 'item'), paddingX: theme.space('inset').x, flexShrink: 0 };
        const bold = theme.text('secondary', { bold: true });
        const progressText = `${theme.format.number(Math.min(index + 1, rows.length))}/${theme.format.number(rows.length)}`;
        const withMatches = (content: string, ranges: readonly (readonly [number, number])[], style: OpenTui.TagStyleMap['text']) =>
            h.text.style({ ...style, wrapMode: 'none', truncate: true }).children(SearchMatcher.segments(content, ranges).map(({ matched, text }) => (matched ? h.span.style(theme.text('accent-text', { bold: true, underline: true })).children(text) : text)));
        const cell = (column: number, grow = 1) => h.box.key(String(column)).style({ flexGrow: grow, flexBasis: 0 });
        const note = (text: string | undefined, style = theme.text('muted')) => text !== undefined && h.text.style({ ...style, flexShrink: 0 }).children(text);
        const visibleRows = rows.slice(offset, offset + height).map(({ item, ranges }, position) => {
            const { box, text, mark } = theme.row({ highlighted: offset + position === index, focused, selected: item.checked === true || selected.includes(item.id), disabled: item.disabled });
            const label = withMatches(item.label, ranges('label'), text);
            return h.box
                .key(item.id)
                .style({ ...box, ...line })
                .prop('clicks', true)
                .on('mouseup', Message.Pressed({ index: offset + position }))
                .children(
                    hasMarks && h.text.style({ ...text, flexShrink: 0 }).children(mark),
                    columns === undefined
                        ? [label, item.detail !== undefined && withMatches(item.detail, ranges('detail'), theme.text('muted'))]
                        : columns.map(({ grow }, column) => cell(column, grow).children(UndefinedOr.match(item.cells?.[column], { onUndefined: () => column === 0 && label, onDefined: (content) => withMatches(content, ranges('cells', column), text) }))),
                );
        });
        return h.box.style({ ...(framed && theme.box({ focused, title, bottomTitle: progressText })), flexDirection: 'column', flexGrow: 1, flexShrink: 1 }).children(
            !framed && note(title, theme.text(focused ? 'neutral-text' : 'secondary', { bold: true })),
            filter !== undefined &&
                h.input
                    .style(theme.field())
                    .value(query)
                    .placeholder(filter.placeholder ?? null)
                    .focused(focused)
                    .on('input', ({ value }) => Message.Queried({ query: value })),
            columns !== undefined &&
                h.box.style(line).children(
                    hasMarks && h.text(' '),
                    columns.map((heading, column) => cell(column, heading.grow).children(h.text.style(bold).children(heading.title))),
                ),
            result.pipe(AsyncResult.cause, Option.toArray).map((cause) => note(Cause.pretty(cause), theme.text('danger-text', { bold: true }))),
            result.waiting && note(loading ?? theme.glyphs.more),
            isLoaded && rows.length === 0 && note(empty),
            rows.length > 0 &&
                h.box
                    .style({ flexDirection: 'row', flexShrink: 1, overflow: 'hidden' })
                    .onMount(TuiScreen.measure().pipe(Mount.map((node) => Message.Resized({ height: node.height }))))
                    .children(
                        h.box
                            .onMount(TuiScreen.reveal({ active: focused, child: index - offset }))
                            .style({ flexDirection: 'column', flexGrow: 1, flexBasis: 0 })
                            .on('mousescroll', ({ scroll }) => UndefinedOr.map(scroll, ({ direction, delta }) => Message.Scrolled({ offset: offset + { up: -delta, down: delta, left: 0, right: 0 }[direction] })))
                            .children(visibleRows),
                        rows.length > height &&
                            h.slider
                                .style({ ...theme.slider(), orientation: 'vertical', width: 1, min: 0, max: rows.length - height, viewPortSize: height })
                                .value(offset)
                                .on('change', ({ value }) => Message.Scrolled({ offset: Math.round(value) })),
                        h.box.style({ width: 0, height: rows.length }),
                    ),
            !framed && note(progressText, bold),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiList };
