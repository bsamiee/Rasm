import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Format } from '@rasm/format/format';
import { Query } from '@rasm/search/query';
import { Array, Cause, Function, Match, Number, Option, Schema, Struct, UndefinedOr, pipe } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Mount, UiSchema, Virtualizer } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const format = new Format({});

// --- [MODELS] --------------------------------------------------------------------------

class Item extends Schema.Opaque<Item>()(Schema.Struct({ id: Schema.String, label: Schema.String, detail: Schema.String.pipe(Schema.optionalKey), cells: Schema.String.pipe(Schema.Array, Schema.optionalKey), disabled: Schema.Boolean.pipe(Schema.optionalKey) })) {}

class State extends Schema.Opaque<State>()(Schema.Struct({ cursor: Schema.Int, query: Schema.String, marked: Schema.Array(Schema.String), viewport: Virtualizer.Model })) {
    static readonly props = (count: number) => ({ count, itemSize: 1, measure: false });

    static readonly scroll = (viewport: Virtualizer.Model, { length, start, height = viewport.height }: { readonly length: number; readonly start: number; readonly height?: number }): Virtualizer.Model => {
        const at = Number.clamp(start, { minimum: 0, maximum: Number.max(0, length - height) });
        return Virtualizer.update(viewport, State.props(length), Virtualizer.Message.MovedViewport({ start: at, height, anchor: null, atStart: at === 0, atEnd: at + height >= length, overflowing: length > height, length, scrolled: null })).model;
    };

    static readonly place = (state: State, { length, cursor, height = state.viewport.height }: { readonly length: number; readonly cursor: number; readonly height?: number }): Pick<State, 'cursor' | 'viewport'> => {
        const at = Number.clamp(cursor, { minimum: 0, maximum: Number.max(0, length - 1) });
        const sized = State.scroll(state.viewport, { length, start: state.viewport.offset, height });
        return { cursor: at, viewport: State.scroll(sized, { length, start: Virtualizer.targetOf(sized, State.props(length), { target: Virtualizer.ScrollTarget.Index({ index: at }), align: 'nearest' }) ?? sized.offset }) };
    };
}

const Message = UiSchema.TaggedEnum({
    Moved: { by: Schema.Int },
    Paged: { by: Schema.Int },
    First: {},
    Last: {},
    Picked: { index: Schema.Int },
    Activated: {},
    Toggled: {},
    Queried: { query: Schema.String },
    Resized: { height: Schema.Int },
    Scrolled: { start: Schema.Int },
});

const Event = UiSchema.TaggedEnum({ Highlighted: { item: Item, index: Schema.Int }, Activated: { item: Item, index: Schema.Int }, Marked: { ids: Schema.Array(Schema.String) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ranked = Function.memoize((items: readonly Item[]) =>
    Query.default.fields(items, {
        fields: {
            label: { value: Struct.get('label'), weight: 3 },
            detail: { value: (item) => item.detail ?? '', weight: 1.5 },
            cells: { value: (item) => item.cells ?? [], weight: 1 },
        },
    }),
);

const queryItems = <A>(items: AsyncResult.AsyncResult<readonly Item[], string>, read: (index: ReturnType<typeof ranked>) => readonly A[]): readonly A[] =>
    items.pipe(
        AsyncResult.value,
        Option.match({
            onNone: Array.empty,
            onSome: (all) => read(ranked(all)),
        }),
    );

const visibleItems = (items: AsyncResult.AsyncResult<readonly Item[], string>, query: string): readonly Item[] => queryItems(items, (index) => index.rank(query));

const resolveRowStyle = Match.type<{ readonly disabled: boolean; readonly marked: boolean }>().pipe(
    Match.when({ disabled: true }, () => (styles: { readonly disabled: OpenTui.TagStyleMap['text']; readonly marked: OpenTui.TagStyleMap['text']; readonly text: OpenTui.TagStyleMap['text'] }) => styles.disabled),
    Match.when({ marked: true }, () => (styles: { readonly disabled: OpenTui.TagStyleMap['text']; readonly marked: OpenTui.TagStyleMap['text']; readonly text: OpenTui.TagStyleMap['text'] }) => styles.marked),
    Match.orElse(() => (styles: { readonly disabled: OpenTui.TagStyleMap['text']; readonly marked: OpenTui.TagStyleMap['text']; readonly text: OpenTui.TagStyleMap['text'] }) => styles.text),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const moveCursor = <R>($: { readonly model: State; readonly props: { readonly items: AsyncResult.AsyncResult<readonly Item[], string> }; readonly evolve: (patch: Partial<State>) => R & { readonly emit: (event: typeof Event.Type) => R } }, target: (items: readonly Item[]) => number): R => {
    const items = visibleItems($.props.items, $.model.query);
    const next = State.place($.model, { length: items.length, cursor: target(items) });
    return Array.get(items, next.cursor).pipe(
        Option.filter(() => next.cursor !== $.model.cursor),
        Option.match({ onNone: () => $.evolve(next), onSome: (item) => $.evolve(next).emit(Event.Highlighted({ item, index: next.cursor })) }),
    );
};

const component = OpenTui.component({
    name: 'List',
    props: Schema.Struct({
        items: AsyncResult.Schema({ success: Schema.Array(Item), error: Schema.String }),
        ground: ColorScheme.Ground.pipe(Schema.optionalKey),
        title: Schema.String.pipe(Schema.optionalKey),
        empty: Schema.String.pipe(Schema.optionalKey),
        focused: Schema.Boolean.pipe(Schema.optionalKey),
        multiple: Schema.Boolean.pipe(Schema.optionalKey),
        filter: Schema.Struct({ placeholder: Schema.String.pipe(Schema.optionalKey) }).pipe(Schema.optionalKey),
        columns: Schema.Struct({ title: Schema.String, grow: Schema.Finite.pipe(Schema.optionalKey) }).pipe(Schema.Array, Schema.optionalKey),
    }),
    model: State,
    message: Message,
    events: Event,
    reads: { theme: Theme.shared },
}).make({
    init: () => ({ cursor: 0, query: '', marked: [], viewport: Virtualizer.init(State.props(0)) }),
    update: {
        Queried: ($, { query }) => $.evolve({ query, ...State.place($.model, { length: visibleItems($.props.items, query).length, cursor: 0 }) }),
        Moved: ($, { by }) => moveCursor($, () => $.model.cursor + by),
        Paged: ($, { by }) => moveCursor($, () => $.model.cursor + by * Number.max(1, $.model.viewport.height)),
        First: ($) => moveCursor($, () => 0),
        Last: ($) => moveCursor($, (items) => items.length - 1),
        Picked: ($, { index }) => moveCursor($, () => index),
        Activated: ($) =>
            Array.get(visibleItems($.props.items, $.model.query), $.model.cursor).pipe(
                Option.filter((item) => item.disabled !== true),
                Option.match({ onNone: () => $.model, onSome: (item) => $.emit(Event.Activated({ item, index: $.model.cursor })) }),
            ),
        Toggled: ($) =>
            Option.match(Array.get(visibleItems($.props.items, $.model.query), $.model.cursor), {
                onNone: () => $.model,
                onSome: ({ id }) => {
                    const marked = Array.contains($.model.marked, id) ? $.model.marked.filter((held) => held !== id) : Array.append($.model.marked, id);
                    return $.evolve({ marked }).emit(Event.Marked({ ids: marked }));
                },
            }),
        Resized: ($, { height }) => $.evolve(State.place($.model, { length: visibleItems($.props.items, $.model.query).length, cursor: $.model.cursor, height })),
        Scrolled: ($, { start }) => $.evolve({ viewport: State.scroll($.model.viewport, { length: visibleItems($.props.items, $.model.query).length, start }) }),
    },
    subscriptions: ({ props, model }) => [
        props.focused !== false &&
            KeyMap.subscribe([
                { on: 'down', message: Message.Moved({ by: 1 }) },
                { on: 'up', message: Message.Moved({ by: -1 }) },
                { on: { chord: 'j' }, message: Message.Moved({ by: 1 }) },
                { on: { chord: 'k' }, message: Message.Moved({ by: -1 }) },
                { on: 'pageDown', message: Message.Paged({ by: 1 }) },
                { on: 'pageUp', message: Message.Paged({ by: -1 }) },
                { on: 'first', message: Message.First() },
                { on: 'last', message: Message.Last() },
                { on: { chord: 'gg' }, message: Message.First() },
                { on: { chord: 'shift+g' }, message: Message.Last() },
                {
                    on: 'accept',
                    message: Message.Activated(),
                    desc: pipe(
                        Array.get(visibleItems(props.items, model.query), model.cursor),
                        Option.filter((item) => item.disabled !== true),
                        Option.map(Struct.get('label')),
                        Option.getOrUndefined,
                    ),
                },
                ...(props.multiple === true ? [{ on: 'toggle', message: Message.Toggled() } as const] : []),
            ]),
    ],
    view: (h, model) => {
        const { theme } = h.reads;
        const { items, ground, empty, filter, columns } = h.props;
        const focused = h.props.focused !== false;
        const shown = queryItems(items, (index) => index.matches(model.query));
        const { offset, height } = model.viewport;
        const marked = new Set(model.marked);
        const line = { ...theme.stack('row', 'item'), paddingX: theme.space('inset').x, flexShrink: 0 };
        const disabledStyle = theme.text('disabled', { ground });
        const markedStyle = theme.text('accent', { ground, emphasis: { bold: true } });
        const matchStyle = theme.text('accent', { ground, emphasis: { bold: true, underline: true } });
        const mutedStyle = theme.text('muted', { ground });
        const position = Option.liftPredicate(shown.length, (count) => count > 0).pipe(Option.map((count) => `${format.number(model.cursor + 1)}/${format.number(count)}`));
        const highlighted = (content: string, ranges: readonly (readonly [number, number])[], style: OpenTui.TagStyleMap['text']) =>
            h.text.style({ ...style, wrapMode: 'none', truncate: true }).children(...Query.segments(content, ranges).map((segment) => (segment.matched ? h.span.style(matchStyle).children(segment.text) : segment.text)));
        const rows = shown.slice(offset, offset + height).map((entry, at) => {
            const { box, text } = theme.row({ ground, selected: offset + at === model.cursor, focused });
            const style = resolveRowStyle({ disabled: entry.item.disabled === true, marked: marked.has(entry.item.id) })({ disabled: disabledStyle, marked: markedStyle, text });
            return h.box
                .key(entry.item.id)
                .style({ ...box, ...line })
                .on('mousedown', Message.Picked({ index: offset + at }))
                .children(
                    columns === undefined
                        ? [highlighted(entry.item.label, entry.spans.label, style), entry.item.detail !== undefined && highlighted(entry.item.detail, entry.spans.detail, mutedStyle)]
                        : columns.map(({ title, grow = 1 }, column) =>
                              h.box
                                  .key(title)
                                  .style({ flexGrow: grow, flexBasis: 0 })
                                  .children(
                                      Array.get(entry.item.cells ?? [], column).pipe(
                                          Option.match({
                                              onNone: () => (column === 0 ? highlighted(entry.item.label, entry.spans.label, style) : null),
                                              onSome: (cell) => highlighted(cell, entry.spans.cells[column] ?? [], style),
                                          }),
                                      ),
                                  ),
                          ),
                );
        });
        const content = [
            ...Array.fromNullishOr(
                UndefinedOr.map(filter, ({ placeholder }) =>
                    h.input
                        .style(theme.field(ground))
                        .value(model.query)
                        .placeholder(placeholder ?? null)
                        .focused(focused)
                        .on('input', ({ value }) => Message.Queried({ query: value })),
                ),
            ),
            ...Array.fromNullishOr(
                UndefinedOr.map(columns, (headings) =>
                    h.box.style(line).children(
                        headings.map(({ title, grow = 1 }) =>
                            h.box
                                .key(title)
                                .style({ flexGrow: grow, flexBasis: 0 })
                                .children(h.text.style(theme.text('secondary', { ground, emphasis: { bold: true } })).children(title)),
                        ),
                    ),
                ),
            ),
            ...AsyncResult.cause(items).pipe(
                Option.map((cause) => h.text.style({ ...theme.text('danger', { ground, emphasis: { bold: true } }), flexShrink: 0 }).children(Cause.pretty(cause))),
                Option.toArray,
            ),
            ...(Array.isReadonlyArrayEmpty(shown)
                ? Array.fromNullishOr(UndefinedOr.map(empty, (text) => h.text.style({ ...mutedStyle, flexShrink: 0 }).children(text)))
                : [
                      h.box.style({ flexDirection: 'row', flexBasis: shown.length }).children(
                          h.box
                              .onMount(Overlay.measure().pipe(Mount.map(({ height: rowsHeight }) => Message.Resized({ height: rowsHeight }))))
                              .style({ flexDirection: 'column', flexGrow: 1 })
                              .on('mousescroll', ({ scroll }) => UndefinedOr.map(scroll, ({ direction, delta }) => Message.Scrolled({ start: offset + { up: -delta, down: delta, left: 0, right: 0 }[direction] })))
                              .children(rows),
                          shown.length > height &&
                              h.slider
                                  .style({ ...theme.scroll(ground).scrollbarOptions?.trackOptions, orientation: 'vertical', width: 1, min: 0, max: shown.length - height, viewPortSize: height })
                                  .value(offset)
                                  .on('change', ({ value }) => Message.Scrolled({ start: Math.round(value) })),
                      ),
                  ]),
        ];
        return UndefinedOr.match(ground, {
            onUndefined: () => h.box.style({ ...theme.frame({ focused, title: h.props.title, bottomTitle: Option.getOrUndefined(position) }), flexDirection: 'column', flexGrow: 1 }).children(...content),
            onDefined: (layer) => {
                const caption = h.text.style({ fg: theme.frame({ ground: layer, focused }).titleColor, flexShrink: 0 });
                return h.box.style({ flexDirection: 'column', flexGrow: 1 }).children(
                    ...Array.fromNullishOr(UndefinedOr.map(h.props.title, (text) => caption.children(text))),
                    ...content,
                    ...position.pipe(
                        Option.map((text) => caption.children(text)),
                        Option.toArray,
                    ),
                );
            },
        });
    },
});

const List = Object.assign(component, { Item, Event });

// --- [EXPORTS] -------------------------------------------------------------------------

export { List };
