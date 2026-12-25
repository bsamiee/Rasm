import type { Format } from '@rasm/format/format';
import { translate } from '@rasm/format/translate';
import { Array, Equivalence, Function, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { type Component, UiSchema, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Checkbox, CheckboxGroup, DirectionProvider, ListNavigation, SortableList, SortableListProps } from 'effect/ui/kit';
import { Indexed } from '#/collection/indexed';
import { SpatialNavigation } from '#/interaction/spatial-navigation';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const roles = { list: { row: 'listitem', cell: undefined }, grid: { row: 'row', cell: 'gridcell' } } as const;
const arrows: Record.ReadonlyRecord<string, 'moveUp' | 'moveDown' | 'moveLeft' | 'moveRight'> = { ArrowUp: 'moveUp', ArrowDown: 'moveDown', ArrowLeft: 'moveLeft', ArrowRight: 'moveRight' };

// --- [TYPES] ---------------------------------------------------------------------------

const Model = Schema.Struct({ selected: Schema.Array(Schema.String), moved: Schema.String.pipe(Schema.Array, Schema.Option), focused: Schema.Option(Schema.Struct({ key: Schema.String, column: Schema.Int })) });
const Message = UiSchema.TaggedEnum({ Selected: { keys: Schema.Array(Schema.String) }, Reordered: { from: Schema.Int, to: Schema.Int }, Moved: { at: Schema.Int }, Picked: {}, Navigated: { index: Schema.Int }, Reconciled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

type Placed = { readonly labels: readonly string[]; readonly position: number; readonly count: number };

const texts = translate(
    'en',
    {
        select: ({ label }: { readonly label: string }) => `Select ${label}`,
        selected: (count: number, format: Format) => format.count(count, { other: 'selected' }),
        reorder: ({ label }: { readonly label: string }) => `Reorder ${label}`,
        moveUp: 'Move up',
        moveDown: 'Move down',
        moveLeft: 'Move left',
        moveRight: 'Move right',
        moveTo: 'Move to position',
        PickedUp: ({ labels, position, count }: Placed, format: Format) => `${format.list(labels)} picked up, position ${format.number(position)} of ${format.number(count)}. Use arrow keys to move, press again to drop, or Escape to cancel.`,
        Moved: ({ labels, position, count }: Placed, format: Format) => `${format.list(labels)} moved to position ${format.number(position)} of ${format.number(count)}.`,
        Dropped: ({ labels, position, count }: Placed, format: Format) => `${format.list(labels)} dropped at position ${format.number(position)} of ${format.number(count)}.`,
        Cancelled: ({ labels, position, count }: Placed, format: Format) => `${format.list(labels)} move canceled, position ${format.number(position)} of ${format.number(count)}.`,
    },
    {
        ar: {
            select: ({ label }) => `تحديد ${label}`,
            selected: (count, format) => format.plural(count, { zero: 'لم يُحدَّد أي عنصر', one: 'عنصر واحد محدد', two: 'عنصران محددان', few: `${format.number(count)} عناصر محددة`, many: `${format.number(count)} عنصرًا محددًا`, other: `${format.number(count)} عنصر محدد` }),
            reorder: ({ label }) => `إعادة ترتيب ${label}`,
            moveUp: 'نقل لأعلى',
            moveDown: 'نقل لأسفل',
            moveLeft: 'نقل لليسار',
            moveRight: 'نقل لليمين',
            moveTo: 'نقل إلى الموضع',
            PickedUp: ({ labels, position, count }, format) => `تم التقاط ${format.list(labels)}، الموضع ${format.number(position)} من ${format.number(count)}. استخدم مفاتيح الأسهم للنقل، واضغط مرة أخرى للإفلات، أو Escape للإلغاء.`,
            Moved: ({ labels, position, count }, format) => `نُقل ${format.list(labels)} إلى الموضع ${format.number(position)} من ${format.number(count)}.`,
            Dropped: ({ labels, position, count }, format) => `أُفلت ${format.list(labels)} في الموضع ${format.number(position)} من ${format.number(count)}.`,
            Cancelled: ({ labels, position, count }, format) => `أُلغي نقل ${format.list(labels)}، الموضع ${format.number(position)} من ${format.number(count)}.`,
        },
        fa: {
            select: ({ label }) => `انتخاب ${label}`,
            selected: (count, format) => format.count(count, { other: 'مورد انتخاب شد' }),
            reorder: ({ label }) => `تغییر ترتیب ${label}`,
            moveUp: 'انتقال به بالا',
            moveDown: 'انتقال به پایین',
            moveLeft: 'انتقال به چپ',
            moveRight: 'انتقال به راست',
            moveTo: 'انتقال به جایگاه',
            PickedUp: ({ labels, position, count }, format) => `${format.list(labels)} برداشته شد، جایگاه ${format.number(position)} از ${format.number(count)}. با کلیدهای جهت‌نما جابه‌جا کنید، برای رها کردن دوباره فشار دهید، یا برای لغو Escape را بزنید.`,
            Moved: ({ labels, position, count }, format) => `${format.list(labels)} به جایگاه ${format.number(position)} از ${format.number(count)} منتقل شد.`,
            Dropped: ({ labels, position, count }, format) => `${format.list(labels)} در جایگاه ${format.number(position)} از ${format.number(count)} رها شد.`,
            Cancelled: ({ labels, position, count }, format) => `جابه‌جایی ${format.list(labels)} لغو شد، جایگاه ${format.number(position)} از ${format.number(count)}.`,
        },
    },
);

const sameOrder = Array.makeEquivalence(Equivalence.String);

const Reorderable = {
    of: <A, I>({ item, key, label }: { readonly item: Schema.Codec<A, I>; readonly key: (item: A) => string; readonly label: (item: A) => string }) => {
        const Events = UiSchema.TaggedEnum({ Reordered: { items: Schema.Array(item) }, Toggled: { selected: Schema.Array(item) } });
        const chosen = (items: readonly A[], selected: ReadonlySet<string>) => items.filter((e) => selected.has(key(e)));
        const place = (items: readonly A[], moving: ReadonlySet<string>, at: (block: readonly A[]) => number) => {
            const [block, rest] = Array.partition(items, (entry) => (moving.has(key(entry)) ? Result.succeed(entry) : Result.fail(entry)));
            const [before, after] = Array.splitAt(rest, Number.clamp(at(block), { minimum: 0, maximum: rest.length }));
            return [...before, ...block, ...after];
        };
        return Html.component({
            name: 'Reorderable',
            props: Schema.Struct({ items: Schema.Array(item), role: Schema.Literals(Struct.keys(roles)), label: Schema.String, disabled: SortableListProps.fields.disabled, orientation: SortableListProps.fields.orientation }),
            model: Model,
            message: Message,
            events: Events,
            reads: { locale: { provider: LocaleProvider, optional: true }, direction: { provider: DirectionProvider, optional: true } },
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
                    const selected = chosen($.props.items, new Set(keys));
                    return $.evolve({ selected: selected.map(key), moved: Option.none() }).emit(Events.Toggled({ selected }));
                },
                Reordered: ($, { from, to }) =>
                    Option.match(Array.get($.props.items, from), {
                        onNone: () => $.model,
                        onSome: (grabbed) => {
                            const selectedSet: ReadonlySet<string> = new Set($.model.selected);
                            const id = key(grabbed);
                            const moving = selectedSet.has(id) ? selectedSet : new Set([id]);
                            return $.evolve({ moved: Option.none() }).emit(Events.Reordered({ items: place($.props.items, moving, (block) => to - block.indexOf(grabbed)) }));
                        },
                    }),
                Moved: ($, { at }) => $.evolve({ moved: Option.some($.model.selected) }).emit(Events.Reordered({ items: place($.props.items, new Set($.model.selected), Function.constant(at)) })),
                Picked: ($) => $.evolve({ moved: Option.none() }),
                Navigated: ($, { index }) => $.evolve({ focused: Option.map(Array.get($.props.items, index % $.props.items.length), (e) => ({ key: key(e), column: Math.floor(index / $.props.items.length) })) }),
            },
            parts: (p, model) => {
                const messages = texts(p.reads.locale);
                const { items, orientation = 'vertical', role } = p.props;
                const itemKeys = items.map(key);
                const row = roles[role];
                const grid = role === 'grid';
                const { previous, next } = ListNavigation.arrowKeys(orientation, (p.reads.direction?.direction ?? 'ltr') === 'rtl');
                const marked = new Set(model.selected);
                const selected = chosen(items, marked);
                const start = Array.findFirstIndex(itemKeys, (id) => marked.has(id));
                const finish = Array.findLastIndex(itemKeys, (id) => marked.has(id));
                const unavailable = p.props.disabled === true || Option.isNone(start);
                const order = new Map(Array.map(itemKeys, (id, at) => [id, at] as const));
                const cellAt = (held: string, col: number) => Option.fromUndefinedOr(order.get(held)).pipe(Option.map((at) => col * items.length + at));
                const focused = Option.match(model.focused, { onNone: () => 0, onSome: ({ key: held, column }) => Option.getOrElse(cellAt(held, column), () => 0) });
                const build = (sortable: Component.Headless.Parts<typeof SortableList>, navigation?: Component.Headless.Parts<typeof SpatialNavigation>) => {
                    const labelled = p.part((b, e: A) => b.attrs({ role: row.row, 'aria-label': grid ? label(e) : undefined }));
                    const picked = p.part('button', (b, e: A) => b.attr('aria-label', messages.reorder({ label: label(e) })).on('click', Message.Picked()));
                    const listed = p.part(sortable.list, (b) => b.attrs({ role, 'aria-label': p.props.label }));
                    const celled = p.part('div', (b) => b.attrs({ role: row.cell }));
                    const movedNote = Option.flatMap(model.moved, (keys) => {
                        const movedSet: ReadonlySet<string> = new Set(keys);
                        return sortable.moving === undefined ? Array.findFirstIndex(items, (e) => movedSet.has(key(e))).pipe(Option.map((at) => messages.Moved({ labels: chosen(items, movedSet).map(label), position: at + 1, count: items.length }))) : Option.none();
                    });
                    const liveNote = Option.fromUndefinedOr(sortable.announcement).pipe(Option.flatMap((a) => Array.findFirst(items, (e) => key(e) === a.id).pipe(Option.map((e) => messages[a._tag]({ labels: [label(e)], position: a.position, count: a.count })))));
                    return {
                        dragging: sortable.dragging,
                        selected,
                        positions: unavailable ? [] : Array.range(0, items.length - selected.length),
                        list: View.wrapPart(listed, <B extends View.PartTarget<'div'>>(el: B) => listed(navigation === undefined ? el : navigation.grid(el))),
                        row: View.wrapPart(labelled, <B extends View.PartTarget<string> & { readonly key: (key: string) => View.PartTarget<string> }>({ element, item: e }: { readonly element: B; readonly item: A }) => sortable.item({ element: labelled(element, e), id: key(e) })),
                        cell: View.wrapPart(celled, <B extends View.PartTarget<'div'>>(el: B, e: A, col: number) => celled(navigation === undefined ? el : Option.match(cellAt(key(e), col), { onNone: () => el, onSome: (at) => navigation.item(el, at) }))),
                        widget: <B extends View.PartTarget<string>>(el: B, e: A, col: number) => (navigation === undefined ? el : Option.match(cellAt(key(e), col), { onNone: () => el, onSome: (at) => navigation.widget(el, at) })),
                        select: <Msg>(h: Html.H<Msg>, { item: e, view }: { readonly item: A; readonly view: (cb: { readonly checked: boolean; readonly root: View.Part<'button', [], never>; readonly indicator: View.Part<'span', [], never> }) => View.Content<Msg> }) =>
                            Checkbox(h, { key: `select-${key(e)}`, props: { value: key(e), disabled: p.props.disabled }, view: (cb) => view({ checked: cb.checked, root: p.part(cb.root, (b) => b.attr('aria-label', messages.select({ label: label(e) }))), indicator: cb.indicator }) }),
                        handle: View.wrapPart(picked, <B extends View.PartTarget<'button'>>({ element, item: e }: { readonly element: B; readonly item: A }) => sortable.handle({ element: picked(element, e), id: key(e) })),
                        actions: p.part((b) => b.attrs({ role: 'group', 'aria-label': messages.selected(selected.length) })),
                        move: p.part('button', (b, toward: 'earlier' | 'later') => {
                            const earlier = toward === 'earlier';
                            const target = Option.flatMap(unavailable ? Option.none() : Option.all([start, finish]), ([first, last]) => {
                                const step = earlier ? { ok: first > 0 || last >= selected.length, at: Number.max(0, first - 1) } : { ok: first < items.length - selected.length, at: first + 1 };
                                return step.ok ? Option.some(step.at) : Option.none();
                            });
                            const movementLabel = Record.get(arrows, earlier ? previous : next).pipe(
                                Option.map((message) => messages[message]),
                                Option.getOrUndefined,
                            );
                            return b.attrs({ type: 'button', 'aria-label': movementLabel, 'aria-disabled': Option.match(target, { onNone: () => 'true' as const, onSome: () => undefined }), 'data-disabled': Option.match(target, { onNone: () => '', onSome: () => undefined }) }).on('click', () =>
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
                        position: p.part('option', (b, at: number) => b.attr('value', `${at}`).children(LocaleProvider.text(p.reads.locale).position({ position: at + 1, count: items.length }))),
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
                            parts: (sortable) => (grid ? p.child(SpatialNavigation, { props: { focused }, onEmit: { Moved: ({ index }) => Message.Navigated({ index }), Activated: () => undefined }, parts: (navigation) => build(sortable, navigation) }) : build(sortable)),
                        }),
                });
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reorderable };
