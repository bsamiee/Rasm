import { Collection } from '@rasm/web-ui/collection';
import { CollectionQuery } from '@rasm/web-ui/collections/query';
import { CollectionTable } from '@rasm/web-ui/collections/table';
import { Localized } from '@rasm/web-ui/localized';
import { Array, Number, Optic, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

interface Folder {
    readonly id: string;
    readonly name: string;
    readonly inside?: readonly Folder[];
}

const Folder: Schema.Codec<Folder> = Schema.Struct({ id: Schema.String, name: Schema.String, inside: Schema.optionalKey(Schema.Array(Schema.suspend(() => Folder))) });

const Order = Schema.Struct({ id: Schema.String, customer: Schema.String, total: Schema.NullOr(Schema.Finite), status: Schema.Literals(['paid', 'pending', 'refunded']) });

const Message = UiSchema.TaggedEnum({
    Queried: { query: CollectionQuery },
    Logged: { text: Schema.String },
    Removed: { ids: Schema.Array(Schema.String) },
    MovedOrders: { orders: Schema.Array(Order), text: Schema.String },
    MovedFolders: { folders: Schema.Array(Folder) },
    Sought: { id: Schema.String },
    Carried: { ids: Schema.Array(Schema.String), basket: Schema.Array(Schema.String) },
    Grew: {},
});

// --- [FIXTURES] ------------------------------------------------------------------------

const folders: readonly Folder[] = [
    {
        id: 'plans',
        name: 'Plans',
        inside: [
            { id: 'ground', name: 'Ground floor' },
            { id: 'upper', name: 'Upper floors', inside: [{ id: 'first', name: 'First floor' }] },
        ],
    },
    { id: 'notes', name: 'Notes' },
];

const orders: readonly (typeof Order.Type)[] = [
    { id: 'a', customer: 'Ann', total: 120, status: 'paid' },
    { id: 'b', customer: 'Bo', total: 9, status: 'pending' },
    { id: 'c', customer: 'Cy 10', total: null, status: 'paid' },
    { id: 'd', customer: 'Cy 9', total: 45, status: 'paid' },
];

const manyFolders = Array.makeBy(60, (index): Folder => ({ id: `folder-${index}`, name: `Folder ${index}`, inside: Array.makeBy(9, (position) => ({ id: `folder-${index}-${position}`, name: `Folder ${index}.${position}` })) }));
const manyOrders = Array.makeBy(600, (index): typeof Order.Type => ({ id: `order-${index}`, customer: `Customer ${index}`, total: index, status: 'paid' }));

const grouped = CollectionQuery.empty.with({ group: { field: 'status' } });

const Folders = Collection.of(Schema.Struct({ id: Schema.String, name: Schema.String }), { key: 'id', toRecord: (folder: Folder) => folder, children: Optic.id<Folder>().optionalKey('inside').notUndefined() });
const Orders = Collection.of(Order, { key: 'id', fields: { status: { options: { paid: 'Paid', pending: 'Pending', refunded: 'Refunded' } } }, disabled: ({ id }) => (id === 'b' ? 'Still being packed' : false) });

const moveOrders = ({ ids, list, before, items }: { readonly ids: readonly string[]; readonly list: string; readonly before: string | null; readonly items: readonly (typeof Order.Type)[] }) =>
    Message.MovedOrders({ orders: items.map((order) => ({ ...order, status: ids.includes(order.id) ? (Order.fields.status.literals.find((status) => status === list) ?? order.status) : order.status })), text: `${ids.join(' ')} to ${list}, before ${before ?? 'nothing'}` });

const OrdersPage = Html.component({
    name: 'OrdersPage',
    props: Schema.Struct({
        variant: Schema.optionalKey(Schema.Literals(['selectable', 'clickable', 'linked', 'plain', 'table', 'tree', 'treeTable', 'movable', 'movableTree', 'movableTable', 'pair', 'growing', 'longList', 'longTree', 'longTable'])),
        query: Schema.optionalKey(CollectionQuery),
        locale: Schema.optionalKey(Schema.String),
        groups: Schema.optionalKey(Schema.Literals(['stacked', 'beside'])),
        removedIds: Schema.optionalKey(Schema.Array(Schema.String)),
    }),
    model: Schema.Struct({ query: CollectionQuery, logged: Schema.String, removedIds: Schema.Array(Schema.String), orders: Schema.Array(Order), folders: Schema.Array(Folder), current: Schema.UndefinedOr(Schema.String), basket: Schema.Array(Schema.String), count: Schema.Int }),
    message: Message,
}).make({
    init: ({ props }) => ({
        query: props.query ?? CollectionQuery.empty,
        logged: '',
        removedIds: props.removedIds ?? [],
        orders: props.variant === 'movableTable' ? manyOrders.slice(14, 20).map((order, index) => ({ ...order, status: index === 5 ? 'pending' : order.status })) : orders,
        folders,
        current: undefined,
        basket: ['d', 'c'],
        count: 3,
    }),
    update: {
        Queried: ($, { query }) => $.evolve({ query }),
        Logged: ($, { text }) => $.evolve({ logged: text }),
        Removed: ($, { ids }) => $.evolve({ removedIds: ids }),
        MovedOrders: ($, { orders: moved, text }) => $.evolve({ orders: moved, logged: text }),
        MovedFolders: ($, { folders: moved }) => $.evolve({ folders: moved }),
        Sought: ($, { id }) => $.evolve({ current: id }),
        Carried: ($, { ids, basket }) => $.evolve({ basket, logged: `took ${ids.join(' ')}` }),
        Grew: ($) => $.evolve({ count: $.model.count + 5 }),
    },
    view: (h, { query, logged, removedIds, orders: listed, folders: tree, current, basket, count }) => {
        const { groups = 'stacked', locale = 'en', variant = 'plain' } = h.props;
        const items = listed.filter(({ id }) => !removedIds.includes(id));
        return Localized(h, {
            props: { locale: new Intl.Locale(locale) },
            view: (attributes) =>
                h.div.attrs(attributes).children(
                    OrdersList(h, {
                        props: { variant, groups, items, tree, query, current, basket, count },
                        onEmit: { Queried: Message.Queried, Logged: Message.Logged, Removed: Message.Removed, MovedOrders: Message.MovedOrders, MovedFolders: Message.MovedFolders, Sought: Message.Sought, Carried: Message.Carried, Grew: () => Message.Grew() },
                    }),
                    h.button
                        .attr('type', 'button')
                        .on('click', Message.Sought({ id: 'first' }))
                        .children('Show first floor'),
                    h.output.attr('aria-label', 'Logged').children(logged),
                ),
        });
    },
});

const OrdersList = Html.component({
    name: 'OrdersList',
    props: Schema.Struct({
        variant: Schema.Literals(['selectable', 'clickable', 'linked', 'plain', 'table', 'tree', 'treeTable', 'movable', 'movableTree', 'movableTable', 'pair', 'growing', 'longList', 'longTree', 'longTable']),
        groups: Schema.Literals(['stacked', 'beside']),
        items: Schema.Array(Order),
        tree: Schema.Array(Folder),
        query: CollectionQuery,
        current: Schema.UndefinedOr(Schema.String),
        basket: Schema.Array(Schema.String),
        count: Schema.Int,
    }),
    model: Schema.Null,
    message: Message,
    events: Message,
    reads: Localized.reads,
}).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => {
        const { groups, items, tree, variant, query, current, basket, count } = h.props;
        const common = { label: 'Orders', items, groups, query, search: 'Search orders', capacity: 3, onQuery: (next: CollectionQuery) => Message.Queried({ query: next }) } as const;
        const commonTree = { label: 'Folders', items: tree, query, search: 'Search folders', onQuery: (next: CollectionQuery) => Message.Queried({ query: next }), itemAction: ({ id }: Folder) => ({ message: Message.Logged({ text: `opened ${id}` }) }) } as const;
        return {
            selectable: () =>
                Orders(h, {
                    ...common,
                    onSelect: ({ ids }) => Message.Logged({ text: [...ids].toSorted().join(' ') }),
                    actions: (inner, { ids }) =>
                        inner.button
                            .attr('type', 'button')
                            .on('click', Message.Removed({ ids: [...ids] }))
                            .children('Remove'),
                }),
            clickable: () => Orders(h, { ...common, itemAction: ({ id }) => ({ message: Message.Logged({ text: `opened ${id}` }) }), onSelect: ({ ids }) => Message.Logged({ text: [...ids].toSorted().join(' ') }) }),
            linked: () => Orders(h, { ...common, itemAction: ({ id }) => ({ href: `#${id}` }) }),
            plain: () => Orders(h, common),
            table: () => Orders(h, { ...common, onSelect: ({ ids }) => Message.Logged({ text: [...ids].toSorted().join(' ') }), layout: CollectionTable({ totals: { total: (rows) => `${Number.sumAll(rows.map(({ total }) => total ?? 0))}` } }) }),
            pair: () =>
                h.div.style({ display: 'flex', gap: '40px' }).children(
                    h.div.key('library').children(Orders(h, { key: 'library', label: 'Library', items: items.filter(({ id }) => !basket.includes(id)), dragType: 'order', onMove: ({ ids }) => Message.Logged({ text: `library moved ${ids.join(' ')}` }) })),
                    h.div.key('basket').children(
                        Orders(h, {
                            key: 'basket',
                            label: 'Basket',
                            items: basket.flatMap((id) => items.filter((order) => order.id === id)),
                            dragType: 'line',
                            accept: ['order'],
                            onMove: ({ ids, before }) => {
                                const remaining = basket.filter((id) => !ids.includes(id));
                                return Message.Carried({ ids, basket: remaining.toSpliced(before === null ? remaining.length : remaining.indexOf(before), 0, ...ids) });
                            },
                        }),
                    ),
                ),
            growing: () =>
                h.div.style({ blockSize: '240px' }).children(
                    h.button.key('grow').attr('type', 'button').on('click', Message.Grew()).children('Add rows'),
                    h.div
                        .key('log')
                        .style({ blockSize: '200px' })
                        .children(Folders(h, { label: 'Log', items: Array.makeBy(count, (index) => ({ id: `${index}`, name: `Line ${index}` })), anchor: 'end' })),
                ),
            longList: () => Orders(h, { label: 'Orders', items: manyOrders, itemAction: ({ id }) => ({ message: Message.Logged({ text: `opened ${id}` }) }) }),
            longTree: () => Folders(h, { label: 'Folders', items: manyFolders }),
            longTable: () => Orders(h, { label: 'Orders', items: manyOrders, itemAction: ({ id }) => ({ message: Message.Logged({ text: `opened ${id}` }) }), layout: CollectionTable() }),
            movableTable: () => Orders(h, { ...common, layout: CollectionTable(), onMove: moveOrders }),
            movable: () => Orders(h, { ...common, canDrop: ({ id }, { list }) => (id === 'a' && list === 'refunded' ? 'Ann keeps her order' : true), onMove: moveOrders }),
            movableTree: () => Folders(h, { label: 'Folders', items: tree, query, onQuery: (next) => Message.Queried({ query: next }), onMove: ({ items: moved }) => Message.MovedFolders({ folders: moved }) }),
            tree: () => Folders(h, { ...commonTree, ...(current !== undefined && { current }) }),
            treeTable: () => Folders(h, { ...commonTree, layout: CollectionTable() }),
        }[variant]();
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const CollectionCases = Case.make(OrdersPage, {
    selectable: { props: { variant: 'selectable' } },
    clickable: { props: { variant: 'clickable' } },
    linked: { props: { variant: 'linked' } },
    plain: { props: {} },
    grouped: { props: { query: grouped } },
    board: { props: { variant: 'clickable', query: grouped, groups: 'beside' } },
    table: { props: { variant: 'table' } },
    groupedTable: { props: { variant: 'table', query: grouped } },
    tree: { props: { variant: 'tree' } },
    treeTable: { props: { variant: 'treeTable', query: CollectionQuery.empty.withColumn(['id', 'name'], 'id', { before: null }) } },
    persian: { props: { variant: 'tree', locale: 'fa' } },
    movable: { props: { variant: 'movable' } },
    pair: { props: { variant: 'pair' } },
    emptyBasket: { props: { variant: 'pair', removedIds: ['c', 'd'] } },
    growing: { props: { variant: 'growing' } },
    movableBoard: { props: { variant: 'movable', query: grouped, groups: 'beside' } },
    movableTree: { props: { variant: 'movableTree' } },
    movableTable: { props: { variant: 'movableTable', query: grouped } },
    longList: { props: { variant: 'longList' } },
    longTree: { props: { variant: 'longTree' } },
    longTable: { props: { variant: 'longTable' } },
    sought: { props: { variant: 'tree', query: CollectionQuery.empty.with({ collapsed: { all: true, except: CollectionQuery.empty.collapsed.except } }) } },
    empty: { props: { removedIds: ['a', 'b', 'c', 'd'] } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CollectionCases };
