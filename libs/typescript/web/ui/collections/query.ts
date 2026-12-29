import { RecordQuery } from '@rasm/records/query';
import { Array, Equal, Function, HashSet, Option, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Values = Schema.NonEmptyArray(Schema.Json);

const Bounds = Schema.Struct({ not: Schema.optionalKey(Values), ...Struct.Record(['gt', 'gte', 'lt', 'lte'], Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite, Schema.Boolean]))) }).check(Schema.isMinProperties(1));

const Condition = Schema.Struct({ field: Schema.String, rule: Schema.Union([Values, Bounds]), paused: Schema.optionalKey(Schema.Boolean) });

const Sort = Schema.Struct({ field: Schema.String, descending: Schema.Boolean });

const Group = Schema.Struct({ field: Schema.String, by: Schema.optionalKey(Schema.Union([Schema.Literals(['day', 'week', 'month', 'quarter', 'year']), Schema.Finite.check(Schema.isGreaterThan(0))])) });

const Column = Schema.Struct({ id: Schema.String, isVisible: Schema.Boolean, width: Schema.NullOr(Schema.Finite.check(Schema.isGreaterThan(0))), pin: Schema.NullOr(Schema.Literals(['start', 'end'])) });

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));

interface RowSchema {
    readonly fields: Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isValues = (rule: (typeof Condition.Type)['rule']): rule is typeof Values.Type => Array.isArray(rule);

const combine = (current: (typeof Condition.Type)['rule'], incoming: (typeof Condition.Type)['rule']): (typeof Condition.Type)['rule'] => {
    const bounds = isValues(current) || isValues(incoming) ? incoming : { ...current, ...incoming, ...(current.not !== undefined && incoming.not !== undefined && { not: Array.union(current.not, incoming.not) }) };
    return isValues(current) && isValues(incoming) ? Array.union(current, incoming) : bounds;
};

const combineByField = (conditions: readonly (typeof Condition.Type)[]) =>
    Map.groupBy(conditions, ({ field, paused }, index) => (paused === true ? index : field))
        .values()
        .map((group) => group.reduce((current, { rule }) => Struct.evolve(current, { rule: (previous) => combine(previous, rule) })))
        .toArray();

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
    static readonly records = Function.memoize((rows: RowSchema) => {
        const record = RecordQuery(rows);
        const codec = Schema.toCodecJson(record);
        return { matches: record.matches, order: record.order, read: Schema.decodeUnknownOption(codec), decode: Schema.decodeUnknownSync(codec) };
    });
    static readonly isValues = isValues;
    static readonly readRule = Schema.decodeUnknownOption(Condition.fields.rule);

    static readonly empty = new CollectionQuery({ text: '', match: 'all', conditions: [], sort: [], group: null, collapsed: { all: false, except: HashSet.empty() }, columns: [], page: null });

    get request(): RecordQuery<Record.ReadonlyRecord<string, Schema.Json>> {
        const active = this.conditions.filter(({ paused }) => paused !== true);
        const text = this.text.trim();
        const group = this.group?.field;
        const terms = group === undefined ? this.sort : [this.sort.find(({ field }) => field === group) ?? { field: group, descending: false }, ...this.sort.filter(({ field }) => field !== group)];
        const order = terms.map(({ field, descending }) => (descending ? { descending: field } : field));
        return {
            ...(text !== '' && { text }),
            ...(Array.isReadonlyArrayNonEmpty(active) && (this.match === 'any' ? { where: Array.map(active, ({ field, rule }) => ({ [field]: rule })) } : { where: Record.fromEntries(active.map(({ field, rule }) => [field, rule] as const)) })),
            ...(order.length > 0 && { order }),
            ...(this.page !== null && { limit: this.page.size, offset: (this.page.number - 1) * this.page.size }),
        };
    }

    with(changes: Partial<(typeof CollectionQuery)['~type.make.in']>): CollectionQuery {
        const next = { ...this, ...changes };
        const isSearched = Struct.keys(changes).some((name) => name !== 'columns' && name !== 'collapsed' && name !== 'page' && !Equal.equals(changes[name], this[name]));
        return new CollectionQuery({ ...next, conditions: next.match === 'all' ? combineByField(next.conditions) : next.conditions, page: next.page !== null && isSearched && changes.page === undefined ? { ...next.page, number: 1 } : next.page });
    }

    withCondition(index: number, ...conditions: readonly (typeof Condition.Type)[]): CollectionQuery {
        return this.with({ conditions: this.conditions.toSpliced(index, 1, ...conditions) });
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
        const available = new Set(ids);
        const matching = this.columns.filter(({ id }) => available.has(id));
        return [
            ...matching,
            ...available
                .difference(new Set(matching.map(Struct.get('id'))))
                .values()
                .map((id) => ({ id, isVisible: true, width: null, pin: null })),
        ];
    }

    withColumn(ids: readonly string[], id: string, { before, ...changes }: Partial<Omit<typeof Column.Type, 'id'>> & { readonly before?: string | null }): CollectionQuery {
        const columns = this.resolveColumns(ids);
        const index = columns.findIndex((column) => column.id === id);
        const column = columns[index];
        const others = columns.toSpliced(index, 1);
        const target = before === undefined || before === id ? index : others.findIndex((other) => other.id === before);
        return this.with({ columns: column === undefined ? columns : others.toSpliced(target === -1 ? others.length : target, 0, { ...column, ...changes }) });
    }

    reconcile(rows: RowSchema): CollectionQuery {
        const { read } = CollectionQuery.records(rows);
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { CollectionQuery, type RowSchema };
