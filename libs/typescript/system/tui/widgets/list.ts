import { OpenTui } from '@effect/ui-opentui';
import type { BoxRenderable } from '@opentui/core';
import { ColorScheme } from '@rasm/color/scheme';
import { Format } from '@rasm/format/format';
import { Query } from '@rasm/search/query';
import { Array, Cause, Effect, Function, Match, Number, Option, Queue, Schema, Stream, String } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Mount, UiSchema, Virtualizer } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const format = new Format({});

// --- [MODELS] --------------------------------------------------------------------------

class Item extends Schema.Opaque<Item>()(Schema.Struct({ id: Schema.String, label: Schema.String, detail: Schema.String.pipe(Schema.optionalKey), cells: Schema.String.pipe(Schema.Array, Schema.optionalKey), disabled: Schema.Boolean.pipe(Schema.optionalKey) })) {}

class State extends Schema.Opaque<State>()(Schema.Struct({ cursor: Schema.Int, query: Schema.String, marked: Schema.Array(Schema.String), viewport: Virtualizer.Model })) {
    static readonly props = (count: number) => ({ count, itemSize: 1, measure: false });

    static readonly scroll = (viewport: Virtualizer.Model, { length, start, height = viewport.height }: { readonly length: number; readonly start: number; readonly height?: number }): Virtualizer.Model => {
        const at = Number.clamp(start, { minimum: 0, maximum: Math.max(0, length - height) });
        return Virtualizer.update(viewport, State.props(length), Virtualizer.Message.MovedViewport({ start: at, height, anchor: null, atStart: at === 0, atEnd: at + height >= length, overflowing: length > height, length, scrolled: null })).model;
    };

    static readonly place = (state: State, { length, cursor, height = state.viewport.height }: { readonly length: number; readonly cursor: number; readonly height?: number }): Pick<State, 'cursor' | 'viewport'> => {
        const at = Number.clamp(cursor, { minimum: 0, maximum: Math.max(0, length - 1) });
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

const ranked = Function.memoize((items: readonly Item[]) => Query.default.index(items, (item) => [item.label, ...Option.toArray(Option.fromUndefinedOr(item.detail)), ...(item.cells ?? [])]));

const visible = (items: AsyncResult.AsyncResult<readonly Item[], string>, query: string) =>
    items.pipe(
        AsyncResult.value,
        Option.match({
            onNone: () => [],
            onSome: (all) =>
                String.isEmpty(query.trim())
                    ? all.map((item) => ({ item, ranges: [] }))
                    : ranked(all)
                          .matches(query)
                          .map(({ item, name, ranges }) => ({ item, ranges: name === item.label ? ranges : [] })),
        }),
    );

const Viewport = Mount.makeStream('@rasm/tui/List/Viewport', {}, (node: BoxRenderable) =>
    Stream.callback<number>((queue) => {
        const report = () => {
            Queue.offerUnsafe(queue, node.height);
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

// --- [COMPOSITION] ---------------------------------------------------------------------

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
    update: ($, message) => {
        const items = visible($.props.items, $.model.query).map(({ item }) => item);
        const current = Array.get(items, $.model.cursor);
        const moved = (cursor: number) => {
            const next = State.place($.model, { length: items.length, cursor });
            return Array.get(items, next.cursor).pipe(
                Option.filter(() => next.cursor !== $.model.cursor),
                Option.match({ onNone: () => $.evolve(next), onSome: (item) => $.evolve(next).emit(Event.Highlighted({ item, index: next.cursor })) }),
            );
        };
        return Message.match(message, {
            Moved: ({ by }) => moved($.model.cursor + by),
            Paged: ({ by }) => moved($.model.cursor + by * Math.max(1, $.model.viewport.height)),
            First: () => moved(0),
            Last: () => moved(items.length - 1),
            Picked: ({ index }) => moved(index),
            Activated: () =>
                current.pipe(
                    Option.filter((item) => item.disabled !== true),
                    Option.match({ onNone: () => $.model, onSome: (item) => $.emit(Event.Activated({ item, index: $.model.cursor })) }),
                ),
            Toggled: () =>
                Option.match(current, {
                    onNone: () => $.model,
                    onSome: ({ id }) => {
                        const marked = Array.contains($.model.marked, id) ? $.model.marked.filter((held) => held !== id) : Array.append($.model.marked, id);
                        return $.evolve({ marked }).emit(Event.Marked({ ids: marked }));
                    },
                }),
            Queried: ({ query }) => $.evolve({ query, ...State.place($.model, { length: visible($.props.items, query).length, cursor: 0 }) }),
            Resized: ({ height }) => $.evolve(State.place($.model, { length: items.length, cursor: $.model.cursor, height })),
            Scrolled: ({ start }) => $.evolve({ viewport: State.scroll($.model.viewport, { length: items.length, start }) }),
        });
    },
    subscriptions: ({ props }) => [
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
                { on: 'accept', message: Message.Activated() },
                ...(props.multiple === true ? [{ on: 'toggle', message: Message.Toggled() } as const] : []),
            ]),
    ],
    view: (h, model) => {
        const { theme } = h.reads;
        const { items, ground, empty, filter, columns } = h.props;
        const focused = h.props.focused !== false;
        const shown = visible(items, model.query);
        const { offset, height } = model.viewport;
        const line = { ...theme.stack('row', 'item'), paddingX: theme.space('inset').x, flexShrink: 0 };
        const position = Option.liftPredicate(shown.length, (count) => count > 0).pipe(Option.map((count) => `${format.number(model.cursor + 1)}/${format.number(count)}`));
        const label = ({ item, ranges }: (typeof shown)[number], style: OpenTui.TagStyleMap['text']) => {
            const [last, parts] = Array.mapAccum(ranges, 0, (from, [start, end]) => [end, [item.label.slice(from, start), h.span.style(theme.text('accent', { ground, emphasis: { bold: true, underline: true } })).children(item.label.slice(start, end))]] as const);
            return h.text.style({ ...style, wrapMode: 'none', truncate: true }).children(...parts.flat(), item.label.slice(last));
        };
        const rows = shown.slice(offset, offset + height).map((entry, at) => {
            const { box, text } = theme.row({ ground, selected: offset + at === model.cursor, focused });
            const style = Match.value({ disabled: entry.item.disabled === true, marked: Array.contains(model.marked, entry.item.id) }).pipe(
                Match.when({ disabled: true }, () => theme.text('disabled', { ground })),
                Match.when({ marked: true }, () => theme.text('accent', { ground, emphasis: { bold: true } })),
                Match.orElse(() => text),
            );
            return h.box
                .key(entry.item.id)
                .style({ ...box, ...line })
                .on('mousedown', Message.Picked({ index: offset + at }))
                .children(
                    columns === undefined
                        ? [label(entry, style), entry.item.detail !== undefined && h.text.style({ ...theme.text('muted', { ground }), wrapMode: 'none', truncate: true }).children(entry.item.detail)]
                        : columns.map(({ title, grow = 1 }, column) =>
                              h.box
                                  .key(title)
                                  .style({ flexGrow: grow, flexBasis: 0 })
                                  .children(Array.get(entry.item.cells ?? [], column).pipe(Option.match({ onNone: () => label(entry, style), onSome: (cell) => h.text.style({ ...style, wrapMode: 'none', truncate: true }).children(cell) }))),
                          ),
                );
        });
        const content = [
            ...Option.fromUndefinedOr(filter).pipe(
                Option.map(({ placeholder }) =>
                    h.input
                        .style(theme.field(ground))
                        .value(model.query)
                        .placeholder(placeholder ?? null)
                        .focused(focused)
                        .on('input', ({ value }) => Message.Queried({ query: value })),
                ),
                Option.toArray,
            ),
            ...Option.fromUndefinedOr(columns).pipe(
                Option.map((headings) =>
                    h.box.style(line).children(
                        headings.map(({ title, grow = 1 }) =>
                            h.box
                                .key(title)
                                .style({ flexGrow: grow, flexBasis: 0 })
                                .children(h.text.style(theme.text('secondary', { ground, emphasis: { bold: true } })).children(title)),
                        ),
                    ),
                ),
                Option.toArray,
            ),
            ...AsyncResult.cause(items).pipe(
                Option.map((cause) => h.text.style({ ...theme.text('danger', { ground, emphasis: { bold: true } }), flexShrink: 0 }).children(Cause.pretty(cause))),
                Option.toArray,
            ),
            ...(Array.isReadonlyArrayEmpty(shown)
                ? Option.fromUndefinedOr(empty).pipe(
                      Option.map((text) => h.text.style({ ...theme.text('muted', { ground }), flexShrink: 0 }).children(text)),
                      Option.toArray,
                  )
                : [
                      h.box.style({ flexDirection: 'row', flexGrow: 1, flexBasis: shown.length }).children(
                          h.box
                              .onMount(Viewport().pipe(Mount.map((rowsHeight) => Message.Resized({ height: rowsHeight }))))
                              .style({ flexDirection: 'column', flexGrow: 1 })
                              .on('mousescroll', ({ scroll }) =>
                                  Option.fromUndefinedOr(scroll).pipe(
                                      Option.map(({ direction, delta }) => Message.Scrolled({ start: offset + { up: -delta, down: delta, left: 0, right: 0 }[direction] })),
                                      Option.getOrUndefined,
                                  ),
                              )
                              .children(rows),
                          shown.length > height &&
                              h.slider
                                  .style({ ...theme.scroll(ground).scrollbarOptions?.trackOptions, orientation: 'vertical', width: 1, min: 0, max: shown.length - height, viewPortSize: height })
                                  .value(offset)
                                  .on('change', ({ value }) => Message.Scrolled({ start: Math.round(value) })),
                      ),
                  ]),
        ];
        return Option.fromUndefinedOr(ground).pipe(
            Option.match({
                onNone: () =>
                    h.box
                        .style({ ...theme.frame({ focused }), flexDirection: 'column', flexGrow: 1, bottomTitle: Option.getOrUndefined(position) })
                        .title(h.props.title)
                        .children(...content),
                onSome: (layer) => {
                    const caption = h.text.style({ fg: theme.frame({ ground: layer, focused }).titleColor, flexShrink: 0 });
                    return h.box.style({ flexDirection: 'column', flexGrow: 1 }).children(
                        ...Option.fromUndefinedOr(h.props.title).pipe(
                            Option.map((text) => caption.children(text)),
                            Option.toArray,
                        ),
                        ...content,
                        ...position.pipe(
                            Option.map((text) => caption.children(text)),
                            Option.toArray,
                        ),
                    );
                },
            }),
        );
    },
});

const List = Object.assign(component, { Item, Event });

// --- [EXPORTS] -------------------------------------------------------------------------

export { List };
