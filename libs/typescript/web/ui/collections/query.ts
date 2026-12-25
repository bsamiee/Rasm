import { RecordQuery } from '@rasm/records/query';
import { Array, Equal, Function, HashSet, Option, Record, Schema, Struct } from 'effect';
import { Component, UiSchema } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

const Values = Schema.NonEmptyArray(Schema.Json);

const Bounds = Schema.Struct({ not: Schema.optionalKey(Values), ...Struct.Record(['gt', 'gte', 'lt', 'lte'], Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite, Schema.Boolean]))) }).check(Schema.isMinProperties(1));

const Condition = Schema.Struct({ field: Schema.String, rule: Schema.Union([Values, Bounds]), paused: Schema.optionalKey(Schema.Boolean) });

const Sort = Schema.Struct({ field: Schema.String, descending: Schema.Boolean });

const Group = Schema.Struct({ field: Schema.String, by: Schema.optionalKey(Schema.Union([Schema.Literals(['day', 'week', 'month', 'quarter', 'year']), Schema.Finite.check(Schema.isGreaterThan(0))])) });

const Column = Schema.Struct({ id: Schema.String, shown: Schema.Boolean, width: Schema.NullOr(Schema.Finite.check(Schema.isGreaterThan(0))), pin: Schema.NullOr(Schema.Literals(['start', 'end'])) });

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));

interface Rows {
    readonly fields: Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isValues = Schema.is(Values);

const combine = (current: (typeof Condition.Type)['rule'], incoming: (typeof Condition.Type)['rule']): (typeof Condition.Type)['rule'] => {
    const bounds = isValues(current) || isValues(incoming) ? incoming : { ...current, ...incoming, ...(current.not !== undefined && incoming.not !== undefined && { not: Array.union(current.not, incoming.not) }) };
    return isValues(current) && isValues(incoming) ? Array.union(current, incoming) : bounds;
};

const combineByField = (conditions: readonly (typeof Condition.Type)[]) =>
    Map.groupBy(conditions, ({ field, paused }, index) => (paused === true ? index : field))
        .values()
        .flatMap(([first, ...others]) => Array.fromNullishOr(first).map((condition) => ({ ...condition, rule: others.reduce((combined, { rule }) => combine(combined, rule), condition.rule) })))
        .toArray();

const readRequest = Function.memoize((rows: Rows) => Schema.decodeUnknownOption(Schema.toCodecJson(RecordQuery(rows))));

// --- [COMPOSITION] ---------------------------------------------------------------------

class CollectionQuery extends Schema.Class<CollectionQuery, { readonly CollectionQuery: unique symbol }>('CollectionQuery')({
    text: Schema.String,
    match: Schema.Literals(['all', 'any']),
    conditions: Schema.Array(Condition),
    sort: Schema.Array(Sort),
    group: Schema.NullOr(Group),
    collapsed: Schema.Struct({ all: Schema.Boolean, except: Schema.HashSet(Schema.String) }),
    columns: Schema.Array(Column),
    page: Schema.NullOr(Schema.Struct({ number: PositiveInt, size: PositiveInt })),
}) {
    static readonly empty = new CollectionQuery({ text: '', match: 'all', conditions: [], sort: [], group: null, collapsed: { all: false, except: HashSet.empty() }, columns: [], page: null });

    get request(): RecordQuery<Record.ReadonlyRecord<string, Schema.Json>> {
        const active = this.conditions.filter(({ paused }) => paused !== true);
        const rules = active.map(({ field, rule }) => ({ [field]: rule }));
        const grouped = Array.fromNullishOr(this.group).filter(({ field }) => !this.sort.some((term) => term.field === field));
        const order = [...grouped.map(({ field }) => field), ...this.sort.map(({ field, descending }) => (descending ? { descending: field } : field))];
        return {
            ...(this.text.trim() !== '' && { text: this.text.trim() }),
            ...(Array.isReadonlyArrayNonEmpty(rules) && (this.match === 'any' ? { where: rules } : { where: Record.fromEntries(active.map(({ field, rule }) => [field, rule] as const)) })),
            ...(order.length > 0 && { order }),
            ...(this.page !== null && { limit: this.page.size, offset: (this.page.number - 1) * this.page.size }),
        };
    }

    with(changes: Partial<(typeof CollectionQuery)['~type.make.in']>): CollectionQuery {
        const next = { ...this, ...changes };
        const isSearched = Struct.keys(changes).some((name) => name !== 'columns' && name !== 'collapsed' && name !== 'page' && !Equal.equals(changes[name], this[name]));
        return new CollectionQuery({ ...next, conditions: next.match === 'all' ? combineByField(next.conditions) : next.conditions, page: next.page !== null && isSearched && changes.page === undefined ? { ...next.page, number: 1 } : next.page });
    }

    toggleSort(field: string, { descending = false, isAdditional = false }: { readonly descending?: boolean; readonly isAdditional?: boolean } = {}): CollectionQuery {
        const index = this.sort.findIndex((term) => term.field === field);
        const next = this.sort[index]?.descending === !descending ? [] : [{ field, descending: index === -1 ? descending : !descending }];
        return this.with({ sort: isAdditional && index !== -1 ? this.sort.toSpliced(index, 1, ...next) : [...(isAdditional ? this.sort : []), ...next] });
    }

    withPageSize(size: number): CollectionQuery {
        return this.with({ page: { number: Math.floor((((this.page?.number ?? 1) - 1) * (this.page?.size ?? size)) / size) + 1, size } });
    }

    isCollapsed(id: string): boolean {
        return this.collapsed.all !== HashSet.has(this.collapsed.except, id);
    }

    toggleCollapsed(id: string, collapsed = !this.isCollapsed(id)): CollectionQuery {
        const { all, except } = this.collapsed;
        return this.with({ collapsed: { all, except: collapsed === all ? HashSet.remove(except, id) : HashSet.add(except, id) } });
    }

    resolveColumns(ids: readonly string[]): CollectionQuery['columns'] {
        const stated = this.columns.filter(({ id }) => ids.includes(id));
        return [...stated, ...ids.filter((id) => !stated.some((column) => column.id === id)).map((id) => ({ id, shown: true, width: null, pin: null }))];
    }

    withColumn(ids: readonly string[], id: string, { before, ...changes }: Partial<Omit<typeof Column.Type, 'id'>> & { readonly before?: string | null }): CollectionQuery {
        const columns = this.resolveColumns(ids).map((column) => (column.id === id ? { ...column, ...changes } : column));
        const isMoved = before !== undefined && before !== id;
        const others = columns.filter((column) => !isMoved || column.id !== id);
        const index = others.findIndex((column) => column.id === before);
        return this.with({ columns: others.toSpliced(index === -1 ? others.length : index, 0, ...columns.filter((column) => isMoved && column.id === id)) });
    }

    reconcile(rows: Rows): CollectionQuery {
        const read = readRequest(rows);
        const isField = (name: string) => Record.has(rows.fields, name);
        return this.with({
            conditions: this.conditions.filter(({ field, rule }) => isField(field) && Option.isSome(read({ where: { [field]: rule } }))),
            sort: this.sort.filter(({ field }) => isField(field)),
            group: this.group !== null && isField(this.group.field) ? this.group : null,
            columns: this.columns.filter(({ id }) => isField(id)),
            page: this.page,
        });
    }
}

const QueryKey = Object.assign(Component.sharedKey({ name: 'Collection', schema: CollectionQuery, message: UiSchema.TaggedEnum({ Queried: { query: CollectionQuery } }), receives: ['Queried'] }), { Queried: UiSchema.TaggedEnum({ Queried: { query: CollectionQuery } }).Queried });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CollectionQuery, QueryKey };
