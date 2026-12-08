import { OpenTui } from '@effect/ui-opentui';
import { type BoxRenderable, TextAttributes } from '@opentui/core';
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
    static readonly props = (count: number) => ({ count, itemSize: 1, measure: false, overscan: 0 });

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
                { key: 'down', message: Message.Moved({ by: 1 }), whileTyping: true },
                { key: 'up', message: Message.Moved({ by: -1 }), whileTyping: true },
                { key: 'j', message: Message.Moved({ by: 1 }) },
                { key: 'k', message: Message.Moved({ by: -1 }) },
                { key: 'pagedown', message: Message.Paged({ by: 1 }), whileTyping: true },
                { key: 'pageup', message: Message.Paged({ by: -1 }), whileTyping: true },
                { key: 'home', message: Message.First() },
                { key: 'end', message: Message.Last() },
                { key: 'gg', message: Message.First() },
                { key: 'shift+g', message: Message.Last() },
                { key: 'return', message: Message.Activated(), whileTyping: true },
                ...(props.multiple === true ? [{ key: 'space', message: Message.Toggled() }] : []),
            ]),
    ],
    view: (h, model) => {
        const { theme } = h.reads;
        const focused = h.props.focused !== false;
        const shown = visible(h.props.items, model.query);
        const plan = Virtualizer.plan(model.viewport, State.props(shown.length));
        const { offset, height } = model.viewport;
        const label = ({ item, ranges }: (typeof shown)[number], style: OpenTui.TagStyleMap['text']) => {
            const [last, parts] = Array.mapAccum(ranges, 0, (from, [start, end]) => [end, [item.label.slice(from, start), h.span.style(theme.text('accent', TextAttributes.BOLD | TextAttributes.UNDERLINE)).children(item.label.slice(start, end))]] as const);
            return h.text.style({ ...style, wrapMode: 'none', truncate: true }).children(...parts.flat(), item.label.slice(last));
        };
        const rows = Array.getSomes(
            plan.items.map((index) =>
                Array.get(shown, index).pipe(
                    Option.map((entry) => {
                        const { box, text } = theme.row({ selected: index === model.cursor, focused });
                        const style = Match.value({ disabled: entry.item.disabled === true, marked: Array.contains(model.marked, entry.item.id) }).pipe(
                            Match.when({ disabled: true }, () => theme.text('disabled')),
                            Match.when({ marked: true }, () => theme.text('accent', TextAttributes.BOLD)),
                            Match.orElse(() => text),
                        );
                        return h.box
                            .key(entry.item.id)
                            .style({ ...box, flexDirection: 'row', gap: 1, paddingX: 1, height: 1 })
                            .on('mousedown', Message.Picked({ index }))
                            .children(
                                h.props.columns === undefined
                                    ? [label(entry, style), entry.item.detail !== undefined && h.text.style({ ...theme.text('muted'), wrapMode: 'none', truncate: true }).children(entry.item.detail)]
                                    : h.props.columns.map(({ title, grow = 1 }, column) =>
                                          h.box
                                              .key(title)
                                              .style({ flexGrow: grow, flexBasis: 0 })
                                              .children(Option.match(Array.get(entry.item.cells ?? [], column), { onNone: () => label(entry, style), onSome: (cell) => h.text.style({ ...style, wrapMode: 'none', truncate: true }).children(cell) })),
                                      ),
                            );
                    }),
                ),
            ),
        );
        const body = h.box.style({ flexDirection: 'row', flexGrow: 1 }).children(
            h.box
                .onMount(Viewport().pipe(Mount.map((rowsHeight) => Message.Resized({ height: rowsHeight }))))
                .style({ flexDirection: 'column', flexGrow: 1 })
                .on('mousescroll', ({ scroll }) =>
                    Option.fromUndefinedOr(scroll).pipe(
                        Option.map(({ direction, delta }) => Message.Scrolled({ start: offset + { up: -delta, down: delta, left: 0, right: 0 }[direction] })),
                        Option.getOrUndefined,
                    ),
                )
                .children(Array.isReadonlyArrayEmpty(shown) && h.props.empty !== undefined ? h.text.style(theme.text('muted')).children(h.props.empty) : rows),
            shown.length > height &&
                h.slider
                    .style({ orientation: 'vertical', width: 1, min: 0, max: shown.length - height, viewPortSize: height, foregroundColor: theme.color('border'), backgroundColor: theme.color('surface') })
                    .value(offset)
                    .on('change', ({ value }) => Message.Scrolled({ start: Math.round(value) })),
        );
        const frame = (...content: readonly OpenTui.NoTextInput<(typeof Message)['Type']>[]) =>
            h.box
                .style({ ...theme.box({ focused }), flexDirection: 'column', flexGrow: 1, bottomTitle: Array.isReadonlyArrayNonEmpty(shown) ? `${format.number(model.cursor + 1)}/${format.number(shown.length)}` : undefined })
                .title(h.props.title)
                .children(
                    h.props.filter !== undefined &&
                        h.input
                            .style(theme.field())
                            .value(model.query)
                            .placeholder(h.props.filter.placeholder ?? null)
                            .focused(focused)
                            .on('input', ({ value }) => Message.Queried({ query: value })),
                    h.props.columns !== undefined &&
                        h.box.style({ flexDirection: 'row', gap: 1, paddingX: 1 }).children(
                            h.props.columns.map(({ title, grow = 1 }) =>
                                h.box
                                    .key(title)
                                    .style({ flexGrow: grow, flexBasis: 0 })
                                    .children(h.text.style(theme.text('secondary', TextAttributes.BOLD)).children(title)),
                            ),
                        ),
                    ...content,
                );
        return AsyncResult.match(h.props.items, {
            onInitial: () => frame(body),
            onSuccess: () => frame(body),
            onFailure: (failure) => frame(h.text.style(theme.text('danger', TextAttributes.BOLD)).children(Cause.pretty(failure.cause)), body),
        });
    },
});

const List = Object.assign(component, { Item, Event });

// --- [EXPORTS] -------------------------------------------------------------------------

export { List };
