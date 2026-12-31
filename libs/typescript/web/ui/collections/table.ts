import { translate } from '@rasm/intl/translate';
import { Move } from '@rasm/web-interaction/pointer/move';
import { SynchronousStream } from '@rasm/web-interaction/synchronous-stream';
import { track } from '@rasm/web-interaction/track';
import { Array, Effect, MutableRef, Number, Option, Record, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Mount, type View } from 'effect/ui';
import type { Collection } from '#/collection';
import type { CollectionQuery } from '#/collections/query';
import type { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const descendingFirst: Record.ReadonlyRecord<string, boolean> = { Flag: true, Instant: true, Number: true, Choice: false, Choices: false, Text: false };

// --- [TYPES] ---------------------------------------------------------------------------

const Width = Schema.Struct({ minimum: Schema.Finite, maximum: Schema.Finite, step: Schema.Finite });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate(
    'en',
    {
        columns: 'Columns',
        options: ({ label }: { readonly label: string }) => `Options for ${label}`,
        width: ({ label }: { readonly label: string }) => `Width of ${label}`,
        ascending: 'Sort ascending',
        descending: 'Sort descending',
        addSort: 'Add to sorting',
        pinStart: 'Pin to start',
        pinEnd: 'Pin to end',
        unpin: 'Unpin',
        moveEarlier: 'Move earlier',
        moveLater: 'Move later',
        resetWidth: 'Reset width',
        hide: 'Hide column',
        reset: 'Reset columns',
        total: 'Total',
    },
    {
        ar: {
            columns: 'الأعمدة',
            options: ({ label }) => `خيارات ${label}`,
            width: ({ label }) => `عرض ${label}`,
            ascending: 'ترتيب تصاعدي',
            descending: 'ترتيب تنازلي',
            addSort: 'إضافة إلى الترتيب',
            pinStart: 'تثبيت في البداية',
            pinEnd: 'تثبيت في النهاية',
            unpin: 'إلغاء التثبيت',
            moveEarlier: 'نقل إلى الأمام',
            moveLater: 'نقل إلى الخلف',
            resetWidth: 'إعادة ضبط العرض',
            hide: 'إخفاء العمود',
            reset: 'إعادة ضبط الأعمدة',
            total: 'المجموع',
        },
        fa: {
            columns: 'ستون‌ها',
            options: ({ label }) => `گزینه‌های ${label}`,
            width: ({ label }) => `پهنای ${label}`,
            ascending: 'مرتب‌سازی صعودی',
            descending: 'مرتب‌سازی نزولی',
            addSort: 'افزودن به مرتب‌سازی',
            pinStart: 'سنجاق به ابتدا',
            pinEnd: 'سنجاق به انتها',
            unpin: 'برداشتن سنجاق',
            moveEarlier: 'انتقال به قبل',
            moveLater: 'انتقال به بعد',
            resetWidth: 'بازنشانی پهنا',
            hide: 'پنهان کردن ستون',
            reset: 'بازنشانی ستون‌ها',
            total: 'جمع',
        },
    },
);

const ColumnResize = Mount.makeStream('ColumnResize', { args: Width }, (node: HTMLElement, initial, changes): Stream.Stream<number | null> => {
    const measure = () => node.closest('th')?.getBoundingClientRect().width ?? 0;
    const widths = MutableRef.make(initial);
    const limit = (width: number) => Math.round(Number.clamp(width, MutableRef.get(widths)));
    const drags = Move.stream(node, { axis: 'inline', threshold: 0 }).pipe(
        Stream.filterMap((event) => {
            const width = measure();
            const preview = Move.Event.is('Moved')(event) ? limit(width + event.offset.inline) - width : undefined;
            node.style.setProperty('--column-resize-offset', preview === undefined ? null : `${preview}px`);
            return Move.Event.is('Ended')(event) && event.offset.inline !== 0 ? Result.succeed(limit(width + event.offset.inline)) : Result.failVoid;
        }),
    );
    const keydown = (state: null, { key }: KeyboardEvent) => {
        const { minimum, maximum, step } = MutableRef.get(widths);
        const delta = node.matches(':dir(rtl)') ? -step : step;
        const byKey: Record.ReadonlyRecord<string, () => number | null> = { ArrowLeft: () => limit(measure() - delta), ArrowRight: () => limit(measure() + delta), Home: () => minimum, End: () => maximum, Enter: () => null };
        return Option.getOrUndefined(Option.map(Record.get(byKey, key), (read) => ({ state, emit: [read()], consume: true })));
    };
    const presses = track<null, null, number | null>({ initial: null, listeners: [[node, { keydown, dblclick: (state) => ({ state, emit: [null] }) }]] }, null);
    return SynchronousStream.merge([drags, presses, Stream.fromEffectDrain(Stream.runForEach(changes, (next) => Effect.sync(() => MutableRef.set(widths, next))))]);
});

const CollectionTable = <Item, Name extends string = string, Msg = never, R = never>({
    cells,
    totals,
    width: { minimum = 48, maximum = 1200, step = 16, pinned = 160 } = {},
}: { readonly width?: Partial<typeof Width.Type> & { readonly pinned?: number }; readonly cells?: Readonly<Partial<Record<NoInfer<Name>, (item: Item, text: View.Input<Msg>) => View.Input<Msg, R>>>>; readonly totals?: Readonly<Partial<Record<NoInfer<Name>, (items: readonly Item[]) => string>>> } = {}) => ({
    draw: (h: Localized<Msg>, collection: Collection<Item, Msg, R>): View.Input<Msg, R> => {
        const { fields, lists, query, rows, title } = collection;
        const messages = texts(h.reads.locale);
        const ids = Struct.keys(fields).filter((id) => Record.has(descendingFirst, fields[id]?.control._tag ?? ''));
        const columns = query.resolveColumns(ids);
        const {
            start = [],
            middle = [],
            end = [],
        } = Object.groupBy(
            columns.filter(({ isVisible }) => isVisible),
            ({ pin }) => pin ?? 'middle',
        );
        const pinnedWidth = Number.clamp(pinned, { minimum, maximum });
        const offsets = (line: typeof columns) => Array.mapAccum(line, 0, (offset, { id, width }) => [offset + (width ?? pinnedWidth), [id, offset] as const] as const)[1];
        const offsetById = new Map([...offsets(start), ...offsets(end.toReversed())]);
        const cellRenderers: Record.ReadonlyRecord<string, ((item: Item, text: View.Input<Msg>) => View.Input<Msg, R>) | undefined> = cells ?? {};
        const totalReaders: Record.ReadonlyRecord<string, ((items: readonly Item[]) => string) | undefined> = totals ?? {};
        const readLabel = (id: string) => fields[id]?.title ?? id;
        const visible = [...start, ...middle, ...end].map(({ id, pin, width }) => {
            const kind = fields[id]?.control._tag;
            const size = width ?? (pin === null ? undefined : pinnedWidth);
            const minimumSize = kind === 'Text' ? '10rem' : '7rem';
            const trackSize = size === undefined ? `minmax(${minimumSize}, ${kind === 'Text' ? 2 : 1}fr)` : `${size}px`;
            return {
                id,
                pin,
                width,
                trackSize,
                minimum: size === undefined ? minimumSize : trackSize,
                descending: descendingFirst[kind ?? ''] ?? false,
                attrs: { 'data-pinned': pin ?? undefined, 'data-numeric': kind === 'Number' ? '' : undefined },
                style: pin === null ? {} : { '--column-offset': `${offsetById.get(id) ?? 0}px` },
            };
        });
        const menuItem = (label: string, next: () => CollectionQuery) => collection.queryTrigger(Part(h.button, 'item', { variant: 'ghost' }).key(label).attr('type', 'button'), next).children(label);
        const header = (column: (typeof visible)[number], index: number) => {
            const { id, pin, width } = column;
            const label = readLabel(id);
            const sort = query.sort.find(({ field }) => field === id);
            const direction = sort?.descending === true ? ('descending' as const) : ('ascending' as const);
            const others = query.sort.filter(({ field }) => field !== id);
            const menuId = h.id('column-menu', `${collection.label}:${id}`);
            const earlier = visible[index - 1];
            const later = visible[index + 1];
            return h.th
                .key(id)
                .attrs({ scope: 'col', role: 'columnheader', 'aria-label': label, 'aria-sort': sort === undefined ? undefined : direction, ...column.attrs })
                .style(column.style)
                .children(
                    collection.queryTrigger(h.button.key('sort').attrs({ type: 'button', class: 'part-CollectionTable-sort' }), () => query.toggleSort(id, { descending: column.descending })).children(label),
                    h.button.key('menu').attrs({ type: 'button', class: 'part-CollectionTable-menuButton', 'aria-label': messages.options({ label }), popovertarget: menuId }),
                    h.div
                        .key('options')
                        .attrs({ id: menuId, popover: 'auto', class: 'part-popup part-CollectionTable-menu', role: 'group', 'aria-label': messages.options({ label }) })
                        .children(
                            menuItem(messages.ascending, () => query.with({ sort: [{ field: id, descending: false }] })),
                            menuItem(messages.descending, () => query.with({ sort: [{ field: id, descending: true }] })),
                            others.length === 0 ? undefined : menuItem(messages.addSort, () => query.with({ sort: [...others, { field: id, descending: sort?.descending ?? false }] })),
                            UndefinedOr.map(earlier, (neighbor) => menuItem(messages.moveEarlier, () => query.withColumn(ids, id, { before: neighbor.id }))),
                            UndefinedOr.map(later, (neighbor) => menuItem(messages.moveLater, () => query.withColumn(ids, neighbor.id, { before: id }))),
                            pin === 'start' ? undefined : menuItem(messages.pinStart, () => query.withColumn(ids, id, { pin: 'start' })),
                            pin === 'end' ? undefined : menuItem(messages.pinEnd, () => query.withColumn(ids, id, { pin: 'end' })),
                            pin === null ? undefined : menuItem(messages.unpin, () => query.withColumn(ids, id, { pin: null })),
                            width === null ? undefined : menuItem(messages.resetWidth, () => query.withColumn(ids, id, { width: null })),
                            visible.length === 1 ? undefined : menuItem(messages.hide, () => query.withColumn(ids, id, { isVisible: false })),
                        ),
                    collection
                        .queryMount(
                            h.div.key('resize'),
                            Mount.map(ColumnResize({ minimum, maximum, step }), (size) => query.withColumn(ids, id, { width: size })),
                        )
                        .attrs({ class: 'part-CollectionTable-resize', role: 'separator', tabindex: '0', 'aria-orientation': 'vertical', 'aria-label': messages.width({ label }), 'aria-valuemin': `${minimum}`, 'aria-valuemax': `${maximum}`, 'aria-valuenow': `${width ?? pinnedWidth}` }),
                );
        };
        const row = ({ id, item, depth }: (typeof rows)[number]) =>
            collection
                .row(
                    h.tr
                        .key(id)
                        .attr('role', 'row')
                        .style({ '--depth': `${depth}` }),
                    id,
                )
                .children(
                    visible.map((column, index) => {
                        const text = collection.text(id, column.id);
                        const content = cellRenderers[column.id]?.(item, text) ?? text;
                        const element = column.id === title ? h.th.attr('scope', 'row') : h.td;
                        return element
                            .key(column.id)
                            .attrs({ role: column.id === title ? 'rowheader' : 'gridcell', ...column.attrs })
                            .style(column.style)
                            .children(index === 0 ? h.div.class('part-CollectionTable-lead').children(collection.controls(id), h.div.class('part-Collection-item').children(content)) : content);
                    }),
                );
        const group = (list: (typeof lists)[number]) => [
            list.title === null
                ? undefined
                : collection
                      .list(h.tbody.key(`heading:${list.id}`).attr('role', 'rowgroup'), list.id)
                      .children(
                          h.tr
                              .attrs({ class: 'part-CollectionTable-heading', role: 'row' })
                              .children(h.td.attrs({ role: 'gridcell', colspan: `${visible.length}` }).children(h.div.class('part-CollectionTable-lead').children(collection.expandButton(h.button, list.id), h.span(list.title), h.span.class('part-Collection-count').children(`${list.count}`)))),
                      ),
            ...list.chunks.map((chunk) => collection.chunk(collection.list(h.tbody.key(chunk.id), list.id), chunk.rows).children(chunk.rows.map(row))),
        ];
        const columnsId = h.id('columns', collection.label);
        const totalItems = Record.isEmptyReadonlyRecord(totalReaders) ? undefined : rows.map(({ item }) => item);
        return h.div.class('part-CollectionTable-container').children(
            h.div
                .key('columns')
                .class('part-CollectionTable-tools')
                .children(
                    Part(h.button, 'button', { size: 's', variant: 'ghost' }).attrs({ type: 'button', popovertarget: columnsId }).children(messages.columns),
                    h.div.attrs({ id: columnsId, popover: 'auto', class: 'part-popup part-CollectionTable-menu', role: 'group', 'aria-label': messages.columns }).children(
                        columns.map(({ id, isVisible }) =>
                            collection
                                .queryTrigger(
                                    Part(h.button, 'item', { variant: 'ghost' })
                                        .key(id)
                                        .attrs({ type: 'button', role: 'checkbox', 'aria-checked': `${isVisible}`, disabled: isVisible && visible.length === 1 ? '' : undefined }),
                                    () => query.withColumn(ids, id, { isVisible: !isVisible }),
                                )
                                .children(readLabel(id)),
                        ),
                        query.columns.length === 0 ? undefined : menuItem(messages.reset, () => query.with({ columns: [] })),
                    ),
                ),
            Part(h.div, 'scroller')
                .key('scroller')
                .children(
                    collection.root(Part(h.table.attr('role', 'grid'), 'table').style({ '--columns': visible.map(Struct.get('trackSize')).join(' '), '--columns-size': `calc(${visible.map(Struct.get('minimum')).join(' + ')})` })).children(
                        h.thead.attr('role', 'rowgroup').children(h.tr.attr('role', 'row').children(visible.map(header))),
                        lists.filter(({ count }) => count > 0).flatMap(group),
                        totalItems === undefined
                            ? undefined
                            : h.tfoot.attr('role', 'rowgroup').children(
                                  h.tr.attr('role', 'row').children(
                                      visible.map((column, index) =>
                                          h.td
                                              .key(column.id)
                                              .attrs({ role: 'gridcell', ...column.attrs })
                                              .style(column.style)
                                              .children(UndefinedOr.match(totalReaders[column.id], { onUndefined: () => (index === 0 ? messages.total : undefined), onDefined: (read) => read(totalItems) })),
                                      ),
                                  ),
                              ),
                    ),
                ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CollectionTable };
