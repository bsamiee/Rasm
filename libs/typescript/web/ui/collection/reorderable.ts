import { Array, Equivalence, Number, Option, Schema, Struct } from 'effect';
import { type Component, UiSchema, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Checkbox, CheckboxGroup, DirectionProvider, SortableList, SortableListProps } from 'effect/ui/kit';
import { Indexed } from '#/collection/indexed';
import { SpatialNavigation } from '#/interaction/spatial-navigation';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const roles = { list: { list: 'list', row: 'listitem', cell: undefined, named: false, navigable: false }, grid: { list: 'grid', row: 'row', cell: 'gridcell', named: true, navigable: true } } as const;
const arrows = { vertical: { ltr: { earlier: 'moveUp', later: 'moveDown' }, rtl: { earlier: 'moveUp', later: 'moveDown' } }, horizontal: { ltr: { earlier: 'moveLeft', later: 'moveRight' }, rtl: { earlier: 'moveRight', later: 'moveLeft' } } } as const;
const sameOrder = Array.makeEquivalence(Equivalence.String);

// --- [MODELS] --------------------------------------------------------------------------

const Model = Schema.Struct({ selected: Schema.Array(Schema.String), moved: Schema.String.pipe(Schema.Array, Schema.Option), focused: Schema.Option(Schema.Struct({ key: Schema.String, column: Schema.Int })) });
const Message = UiSchema.TaggedEnum({ Selected: { keys: Schema.Array(Schema.String) }, Reordered: { from: Schema.Int, to: Schema.Int }, Moved: { at: Schema.Int }, Picked: {}, Navigated: { index: Schema.Int }, Reconciled: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Reorderable = {
    of: <A, I>({ item, key, label }: { readonly item: Schema.Codec<A, I>; readonly key: (item: A) => string; readonly label: (item: A) => string }) => {
        const Events = UiSchema.TaggedEnum({ Reordered: { items: Schema.Array(item) }, Toggled: { selected: Schema.Array(item) } });
        const chosen = (items: readonly A[], selected: ReadonlySet<string>) => items.filter((e) => selected.has(key(e)));
        const place = (items: readonly A[], moving: ReadonlySet<string>, at: number) => {
            const rest = items.filter((e) => !moving.has(key(e)));
            const [before, after] = Array.splitAt(rest, Number.clamp(at, { minimum: 0, maximum: rest.length }));
            return [...before, ...chosen(items, moving), ...after];
        };
        return Html.component({
            name: 'Reorderable',
            props: Schema.Struct({ items: Schema.Array(item), role: Schema.Literals(Struct.keys(roles)), label: Schema.String, disabled: SortableListProps.fields.disabled, orientation: SortableListProps.fields.orientation }),
            model: Model,
            message: Message,
            events: Events,
            reads: { locale: { provider: Messages.Locale, optional: true }, direction: { provider: DirectionProvider, optional: true } },
        }).make({
            init: () => ({ selected: [], moved: Option.none(), focused: Option.none() }),
            onPropsChange: (props, prev) => (sameOrder(props.items.map(key), prev.items.map(key)) ? undefined : Message.Reconciled()),
            update: {
                Reconciled: ($) => {
                    const keys = $.props.items.map(key);
                    const keySet: ReadonlySet<string> = new Set(keys);
                    const selectedSet: ReadonlySet<string> = new Set($.model.selected);
                    const selected = keys.filter((k) => selectedSet.has(k));
                    const focused = Option.filter($.model.focused, ({ key: cur }) => keySet.has(cur));
                    return sameOrder(selected, $.model.selected) && Option.isSome(focused) === Option.isSome($.model.focused) ? $.model : $.evolve({ selected, focused });
                },
                Selected: ($, { keys }) => {
                    const keySet: ReadonlySet<string> = new Set(keys);
                    const selected = $.props.items.filter((e) => keySet.has(key(e)));
                    return $.evolve({ selected: selected.map(key), moved: Option.none() }).emit(Events.Toggled({ selected }));
                },
                Reordered: ($, { from, to }) =>
                    Option.match(Array.get($.props.items, from), {
                        onNone: () => $.model,
                        onSome: (grabbed) => {
                            const selectedSet: ReadonlySet<string> = new Set($.model.selected);
                            const moving = selectedSet.has(key(grabbed)) ? selectedSet : new Set([key(grabbed)]);
                            return $.evolve({ moved: Option.none() }).emit(Events.Reordered({ items: place($.props.items, moving, to - chosen($.props.items, moving).indexOf(grabbed)) }));
                        },
                    }),
                Moved: ($, { at }) => $.evolve({ moved: Option.some($.model.selected) }).emit(Events.Reordered({ items: place($.props.items, new Set($.model.selected), at) })),
                Picked: ($) => $.evolve({ moved: Option.none() }),
                Navigated: ($, { index }) => $.evolve({ focused: Option.map(Array.get($.props.items, index % $.props.items.length), (e) => ({ key: key(e), column: Math.floor(index / $.props.items.length) })) }),
            },
            parts: (p, model) => {
                const messages = Messages.builtin(p.reads.locale);
                const { items, orientation = 'vertical' } = p.props;
                const itemKeys = items.map(key);
                const role = roles[p.props.role];
                const marked = new Set(model.selected);
                const selected = chosen(items, marked);
                const start = Array.findFirstIndex(items, (e) => marked.has(key(e)));
                const finish = Array.findLastIndex(items, (e) => marked.has(key(e)));
                const unavailable = p.props.disabled === true || Option.isNone(start);
                const order = new Map(Array.map(itemKeys, (id, at) => [id, at] as const));
                const cellAt = (held: string, col: number) => Option.fromUndefinedOr(order.get(held)).pipe(Option.map((at) => col * items.length + at));
                const focused = Option.match(model.focused, { onNone: () => 0, onSome: ({ key: held, column }) => Option.getOrElse(cellAt(held, column), () => 0) });
                const build = (sortable: Component.Headless.Parts<typeof SortableList>, navigation?: Component.Headless.Parts<typeof SpatialNavigation>) => {
                    const picked = p.part('button', (b) => b.on('click', Message.Picked()));
                    const listed = p.part(sortable.list, (b) => b.attrs({ role: role.list, 'aria-label': p.props.label }));
                    const celled = p.part('div', (b) => b.attrs({ role: role.cell }));
                    const stop = (e: A, col: number) => (navigation === undefined ? Option.none<number>() : cellAt(key(e), col));
                    const movedNote = Option.flatMap(model.moved, (keys) => {
                        const movedSet: ReadonlySet<string> = new Set(keys);
                        return sortable.moving === undefined ? Array.findFirstIndex(items, (e) => movedSet.has(key(e))).pipe(Option.map((at) => messages.Moved({ label: chosen(items, movedSet).map(label), position: at + 1, count: items.length }))) : Option.none();
                    });
                    const liveNote = Option.fromUndefinedOr(sortable.announcement).pipe(Option.flatMap((a) => Array.findFirst(items, (e) => key(e) === a.id).pipe(Option.map((e) => messages[a._tag]({ label: label(e), position: a.position, count: a.count })))));
                    return {
                        dragging: sortable.dragging,
                        selected,
                        positions: unavailable ? [] : Array.range(0, items.length - selected.length),
                        list: View.wrapPart(listed, <B extends View.PartTarget<'div'>>(el: B) => listed(navigation === undefined ? el : navigation.grid(el))),
                        row: View.wrapPart(sortable.item, <B extends Parameters<typeof sortable.item>[0]['element'] & { readonly attrs: (a: Html.Attributes) => B }>({ element, item: e }: { readonly element: B; readonly item: A }) =>
                            sortable.item({ element: element.attrs({ role: role.row, 'aria-label': role.named ? label(e) : undefined }), id: key(e) }),
                        ),
                        cell: View.wrapPart(celled, <B extends View.PartTarget<'div'>>(el: B, e: A, col: number) => celled(navigation === undefined ? el : Option.match(stop(e, col), { onNone: () => el, onSome: (at) => navigation.item(el, at) }))),
                        widget: <B extends View.PartTarget<string>>(el: B, e: A, col: number) => (navigation === undefined ? el : Option.match(stop(e, col), { onNone: () => el, onSome: (at) => navigation.widget(el, at) })),
                        select: <Msg>(h: Html.H<Msg>, { item: e, view }: { readonly item: A; readonly view: (cb: { readonly checked: boolean; readonly root: View.Part<'button', [], never>; readonly indicator: View.Part<'span', [], never> }) => View.Content<Msg> }) =>
                            Checkbox(h, { key: `select-${key(e)}`, props: { value: key(e), disabled: p.props.disabled }, view: (cb) => view({ checked: cb.checked, root: p.part(cb.root, (b) => b.attr('aria-label', messages.select({ label: label(e) }))), indicator: cb.indicator }) }),
                        handle: View.wrapPart(sortable.handle, <B extends Parameters<typeof sortable.handle>[0]['element'] & { readonly attrs: (a: Html.Attributes) => B }>({ element, item: e }: { readonly element: B; readonly item: A }) =>
                            sortable.handle({ element: picked(element.attrs({ 'aria-label': messages.reorder({ label: label(e) }) })), id: key(e) }),
                        ),
                        actions: p.part((b) => b.attrs({ role: 'group', 'aria-label': messages.selected(selected.length) })),
                        move: p.part('button', (b, toward: 'earlier' | 'later') => {
                            const target = Option.flatMap(unavailable ? Option.none() : Option.all([start, finish]), ([first, last]) => {
                                const step = toward === 'earlier' ? { ok: first > 0 || last >= selected.length, at: Number.max(0, first - 1) } : { ok: first < items.length - selected.length, at: first + 1 };
                                return step.ok ? Option.some(step.at) : Option.none();
                            });
                            return b
                                .attrs({
                                    type: 'button',
                                    'aria-label': messages[arrows[orientation][Messages.direction(p.reads)][toward]],
                                    'aria-disabled': Option.match(target, { onNone: () => 'true' as const, onSome: () => undefined }),
                                    'data-disabled': Option.match(target, { onNone: () => '', onSome: () => undefined }),
                                })
                                .on('click', () =>
                                    target.pipe(
                                        Option.map((at) => Message.Moved({ at })),
                                        Option.getOrUndefined,
                                    ),
                                );
                        }),
                        moveTo: p.part('select', (b) => {
                            const s = b.attr('aria-label', messages.moveTo).disabled(unavailable);
                            return s.value(Option.match(start, { onNone: () => '', onSome: (at) => `${at}` })).on('change', ({ value }) =>
                                Indexed.decode(value).pipe(
                                    Option.map((at) => Message.Moved({ at })),
                                    Option.getOrUndefined,
                                ),
                            );
                        }),
                        position: p.part('option', (b, at: number) => b.attr('value', `${at}`).children(messages.position({ position: at + 1, count: items.length }))),
                        status: p.part(sortable.status, (b) => b.attrs({ 'data-reorderable-status': '', 'data-visually-hidden': '' }).children(Option.getOrUndefined(movedNote) ?? Option.getOrUndefined(liveNote))),
                    };
                };
                return p.child(CheckboxGroup, {
                    props: { value: model.selected, disabled: p.props.disabled },
                    onEmit: { Updated: ({ value }) => Message.Selected({ keys: value }) },
                    parts: () =>
                        p.child(SortableList, {
                            props: { items: itemKeys, disabled: p.props.disabled, orientation },
                            onEmit: ({ from, to }) => Message.Reordered({ from, to }),
                            parts: (sortable) => (role.navigable ? p.child(SpatialNavigation, { props: { focused }, onEmit: { Moved: ({ index }) => Message.Navigated({ index }), Activated: () => undefined }, parts: (navigation) => build(sortable, navigation) }) : build(sortable)),
                        }),
                });
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reorderable };
