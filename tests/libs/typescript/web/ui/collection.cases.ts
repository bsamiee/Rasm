import { Collection } from '@rasm/web-ui/collection';
import { CollectionQuery } from '@rasm/web-ui/collections/query';
import { CollectionTable } from '@rasm/web-ui/collections/table';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Number, Optic, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Order = Schema.Struct({ id: Schema.String, customer: Schema.String, total: Schema.NullOr(Schema.Finite), status: Schema.Literals(['paid', 'pending', 'refunded']) });

const orders: readonly (typeof Order.Type)[] = [
    { id: 'a', customer: 'Ann', total: 120, status: 'paid' },
    { id: 'b', customer: 'Bo', total: 9, status: 'pending' },
    { id: 'c', customer: 'Cy 10', total: null, status: 'paid' },
    { id: 'd', customer: 'Cy 9', total: 45, status: 'paid' },
];

const Orders = Collection.of(Order, { key: 'id', fields: { status: { options: { paid: 'Paid', pending: 'Pending', refunded: 'Refunded' } } }, disabled: ({ id }) => (id === 'b' ? 'Still being packed' : false) });

interface Folder {
    readonly id: string;
    readonly name: string;
    readonly inside?: readonly Folder[];
}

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

const Folders = Collection.of(Schema.Struct({ id: Schema.String, name: Schema.String }), { key: 'id', toRecord: (folder: Folder) => folder, children: Optic.id<Folder>().optionalKey('inside').notUndefined() });

const Message = UiSchema.TaggedEnum({ Queried: { query: CollectionQuery }, Logged: { text: Schema.String }, Removed: { ids: Schema.Array(Schema.String) } });

const OrdersPage = Html.component({
    name: 'OrdersPage',
    props: Schema.Struct({
        variant: Schema.optionalKey(Schema.Literals(['selectable', 'clickable', 'linked', 'plain', 'table', 'tree'])),
        query: Schema.optionalKey(CollectionQuery),
        locale: Schema.optionalKey(Schema.String),
        groups: Schema.optionalKey(Schema.Literals(['stacked', 'beside'])),
        removedIds: Schema.optionalKey(Schema.Array(Schema.String)),
    }),
    model: Schema.Struct({ query: CollectionQuery, logged: Schema.String, removedIds: Schema.Array(Schema.String) }),
    message: Message,
}).make({
    init: ({ props }) => ({ query: props.query ?? CollectionQuery.empty, logged: '', removedIds: props.removedIds ?? [] }),
    update: { Queried: ($, { query }) => $.evolve({ query }), Logged: ($, { text }) => $.evolve({ logged: text }), Removed: ($, { ids }) => $.evolve({ removedIds: ids }) },
    view: (h, { query, logged, removedIds }) => {
        const { groups = 'stacked', locale = 'en', variant = 'plain' } = h.props;
        const items = orders.filter(({ id }) => !removedIds.includes(id));
        return LocaleProvider(h, {
            props: { locale: new Intl.Locale(locale) },
            view: (attributes) => h.div.attrs(attributes).children(OrdersList(h, { props: { variant, groups, items, query }, onEmit: { Queried: Message.Queried, Logged: Message.Logged, Removed: Message.Removed } }), h.output.attr('aria-label', 'Logged').children(logged)),
        });
    },
});

const OrdersList = Html.component({
    name: 'OrdersList',
    props: Schema.Struct({ variant: Schema.Literals(['selectable', 'clickable', 'linked', 'plain', 'table', 'tree']), groups: Schema.Literals(['stacked', 'beside']), items: Schema.Array(Order), query: CollectionQuery }),
    model: Schema.Null,
    message: Message,
    events: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => {
        const { groups, items, variant, query } = h.props;
        const common = { label: 'Orders', items, groups, query, search: 'Search orders', capacity: 3, onQuery: (next: CollectionQuery) => Message.Queried({ query: next }) } as const;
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
            tree: () => Folders(h, { label: 'Folders', items: folders, query, search: 'Search folders', onQuery: (next) => Message.Queried({ query: next }), itemAction: ({ id }) => ({ message: Message.Logged({ text: `opened ${id}` }) }) }),
        }[variant]();
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const grouped = CollectionQuery.empty.with({ group: { field: 'status' } });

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
    persian: { props: { variant: 'tree', locale: 'fa' } },
    empty: { props: { removedIds: ['a', 'b', 'c', 'd'] } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CollectionCases };
