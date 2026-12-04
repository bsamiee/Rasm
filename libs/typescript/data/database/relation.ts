import { Array, Data, Duration, Effect, Equal, Function, HashMap, HashSet, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { SqlClient, SqlSchema, type Statement } from 'effect/sql';
import { Column } from '#/column';
import { Engine } from '#/engine';
import type { methods, referentialActions } from '#/reconcile';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Schema.Struct.Fields & Readonly<Record<PropertyKey, Column['schema']>>;
type Where<F extends Fields> = { readonly [K in keyof F & string]?: null | Array.NonEmptyReadonlyArray<Extract<F[K]['Encoded'], string | number>> | { readonly not: null | Array.NonEmptyReadonlyArray<Extract<F[K]['Encoded'], string | number>> } };
type Present<F extends Fields> = string extends keyof F ? string : { readonly [K in keyof F]: null extends F[K]['Encoded'] ? never : K }[keyof F] & string;
type Words = Readonly<{ configuration: string; filters: readonly string[]; tokenize: string }>;
type RelationOptions<F extends Fields> = Readonly<{
    key?: Array.NonEmptyReadonlyArray<Present<F>>;
    defaults?: { readonly [K in keyof F]?: Exclude<F[K]['Encoded'], Uint8Array | readonly number[]> };
    projections?: Readonly<Partial<Record<keyof F & string, { readonly from: keyof F & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<F> }>>>;
    indexes?: readonly {
        readonly columns: Array.NonEmptyReadonlyArray<(keyof F & string) | { readonly casefold: keyof F & string }>;
        readonly unique?: true;
        readonly where?: Where<F>;
        readonly include?: readonly (keyof F & string)[];
        readonly method?: (typeof methods)[number];
    }[];
    references?: readonly { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly table: Relation; readonly onDelete?: (typeof referentialActions)[number] }[];
    search?: { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly tokenizer: 'trigram' | Words };
    withoutRowid?: true;
    tenant?: { readonly column: Present<F>; readonly setting: string };
    mergeTree?: { readonly expires?: { readonly column: Present<F>; readonly after: Duration.Input }; readonly version?: Present<F>; readonly codecs?: Readonly<Partial<Record<keyof F & string, Array.NonEmptyReadonlyArray<string>>>> };
    renamed?: Readonly<Partial<Record<keyof F & string, string>>>;
    renamedFrom?: string;
    retype?: readonly (keyof F & string)[];
    documents?: { readonly [K in keyof F]?: readonly Schema.Codec<F[K]['Type'], F[K]['Encoded']>[] };
    retired?: readonly string[];
    retiredIndexes?: readonly Array.NonEmptyReadonlyArray<string>[];
}>;
type Written<F extends Fields, O extends RelationOptions<F>> = Schema.Struct.Type<Omit<F, keyof O['projections']>>;
type Selection<F extends Fields> = { readonly [K in keyof F & string]?: Array.NonEmptyReadonlyArray<F[K]['Type']> | { readonly not: Array.NonEmptyReadonlyArray<F[K]['Type']> } };

// --- [MODELS] --------------------------------------------------------------------------

const Row = Schema.Record(Schema.String, Schema.Unknown);
const Search = Schema.Struct({ text: Schema.String, pattern: Schema.String, count: Schema.Natural, marks: Schema.Option(Schema.Struct({ open: Schema.String, close: Schema.String })) });
class Relation<const Shape extends Fields = Fields, const Options extends RelationOptions<Shape> = object> extends Data.Class<{
    readonly schema: Schema.Struct<Shape>;
    readonly options: Option.Option<Options>;
    readonly name: string;
    readonly renamedFrom: Option.Option<string>;
    readonly key: Array.NonEmptyReadonlyArray<string>;
    readonly columns: Readonly<Record<keyof Shape & string, Column>>;
    readonly indexes: readonly {
        readonly keys: Array.NonEmptyReadonlyArray<{ readonly column: string; readonly casefold: boolean }>;
        readonly unique: boolean;
        readonly include: readonly string[];
        readonly where: ReturnType<typeof Column.Projection.Where>['where'];
        readonly method: (typeof methods)[number];
        readonly parts: readonly string[];
    }[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string; readonly key: Array.NonEmptyReadonlyArray<string>; readonly onDelete: (typeof referentialActions)[number] }[];
    readonly search: Option.Option<{ readonly columns: Array.NonEmptyReadonlyArray<Column>; readonly tokenizer: { readonly _tag: 'Trigram' } | ({ readonly _tag: 'Words' } & Words) }>;
    readonly withoutRowid: boolean;
    readonly tenant: Option.Option<{ readonly column: Column; readonly setting: string }>;
    readonly mergeTree: { readonly expires: Option.Option<{ readonly column: string; readonly after: Duration.Duration }>; readonly version: Option.Option<string>; readonly codecs: Readonly<Record<string, Array.NonEmptyReadonlyArray<string>>> };
    readonly retired: { readonly columns: readonly string[]; readonly indexes: readonly (readonly string[])[] };
}> {
    static readonly make = <const F extends Fields, const O extends RelationOptions<F> = object>(name: string, fields: F, ...[options]: 'id' extends Present<F> ? readonly [options?: O] : readonly [options: O & { readonly key: Array.NonEmptyReadonlyArray<Present<F>> }]): Relation<F, O> =>
        new Relation<F, O>({ schema: Schema.Struct(fields), options: Option.fromUndefinedOr(options), name, ...define<F>(fields, options ?? {}, Function.identity) });
    static readonly insert = <F extends Fields, O extends RelationOptions<F>>(relation: Relation<F, O>, rows: Array.NonEmptyReadonlyArray<Written<F, O>>) => Effect.catchTag(relation.#queries(relation).insert(rows), 'NoSuchElementError', Effect.die);
    static readonly upsert = Effect.fnUntraced(function* <F extends Fields, O extends RelationOptions<F>>(relation: Relation<F, O>, rows: Array.NonEmptyReadonlyArray<Written<F, O>>, ...kept: readonly Exclude<keyof F & string, keyof O['projections']>[]) {
        const { upsert, pickKey } = relation.#queries(relation);
        const offered = HashMap.fromIterable(rows.map((row) => [pickKey(row), row] as const));
        const written = yield* upsert({ rows, kept });
        return yield* Option.all(
            written.map(({ key, inserted }) => {
                const found = HashMap.get(offered, key);
                return Option.isSome(found) ? Option.some({ row: found.value, inserted }) : Option.none();
            }),
        ).pipe(Effect.fromOption, Effect.orDie);
    });
    static readonly ensure = <F extends Fields, O extends RelationOptions<F>>(relation: Relation<F, O>, rows: Array.NonEmptyReadonlyArray<Written<F, O>>) => Effect.catchTag(relation.#queries(relation).ensure(rows), 'NoSuchElementError', Effect.die);
    static readonly select = <F extends Fields, O extends RelationOptions<F>>(
        relation: Relation<F, O>,
        where: Selection<F>,
        { order = [], limit, per }: { readonly order?: readonly ((keyof F & string) | { readonly descending: keyof F & string })[] } & ({ readonly limit?: number; readonly per?: never } | { readonly limit: number; readonly per: keyof F & string }) = {},
    ) => relation.#queries(relation).select({ where, order, limit: Option.fromUndefinedOr(limit), per: Option.fromUndefinedOr(per) });
    static readonly remove = <F extends Fields, O extends RelationOptions<F>>(relation: Relation<F, O>, where: Selection<F>) => relation.#queries(relation).remove(where);
    static readonly search = <F extends Fields, O extends RelationOptions<F> & { readonly search: NonNullable<RelationOptions<F>['search']> }>(relation: Relation<F, O>, text: string, limit: number, marks?: { readonly open: string; readonly close: string }) =>
        relation.#queries(relation).search.pipe(
            Effect.fromOption,
            Effect.orDie,
            Effect.flatMap((find) => find({ text, pattern: `%${text.replaceAll(/[\\%_]/gu, String.raw`\$&`)}%`, count: limit, marks: Option.fromUndefinedOr(marks) })),
        );
    static readonly withTenant = Effect.fnUntraced(function* <F extends Fields, O extends RelationOptions<F> & { readonly tenant: NonNullable<RelationOptions<F>['tenant']> }, A, E, R>(relation: Relation<F, O>, id: F[O['tenant']['column']]['Type'], effect: Effect.Effect<A, E, R>) {
        const { column, setting } = yield* relation.tenant.pipe(Effect.fromOption, Effect.orDie);
        const [sql, engine, encoded] = yield* Effect.all([SqlClient.SqlClient, Engine, Schema.encodeEffect(column.schema)(id)]);
        const scoped = yield* Effect.orDie(Effect.fromNullishOr(engine.rows?.tenant));
        return yield* sql.withTransaction(Effect.andThen(scoped(sql, setting, encoded), effect));
    });
    readonly #queries = Function.memoize((self: Relation<Shape, Options>) => compileQueries(self));
    readonly #named = Function.memoize((rename: (name: string) => string) => new Relation<Shape, Options>({ ...this, name: rename(this.name), ...define(this.schema.fields, Option.getOrUndefined(this.options) ?? {}, rename) }));
    get paths() {
        return Array.filterMap(Object.values<Column>(this.columns), ({ projection }) => (Option.isSome(projection) && Column.Projection.$is('Path')(projection.value) ? Result.succeed(projection.value.jsonPath) : Result.failVoid));
    }
    named(rename: (name: string) => string) {
        return this.#named(rename);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFINITIONS]

const parseConditions = (where: Where<Fields>, rename: (name: string) => string): ReturnType<typeof Column.Projection.Where>['where'] =>
    Record.collect(Record.filter(where, Predicate.isNotUndefined), (field, rule) => (rule !== null && 'not' in rule ? { column: rename(field), negated: true, values: Option.fromNullOr(rule.not) } : { column: rename(field), negated: false, values: Option.fromNullOr(rule) }));
const define = <F extends Fields>(fields: F, options: RelationOptions<F>, rename: (name: string) => string) => {
    const key = Array.map(options.key ?? Array.make('id'), rename);
    const retired = (options.retired ?? []).map(rename);
    const declared = (options.indexes ?? []).map(({ columns, unique = false, include = [], where = {}, method = 'btree' }) => ({
        keys: Array.map(columns, (entry) => (typeof entry === 'string' ? { column: rename(entry), casefold: false } : { column: rename(entry.casefold), casefold: true })),
        unique,
        include: include.map(rename),
        where: parseConditions(where, rename),
        method,
    }));
    const linked = (options.references ?? []).map(({ columns: linking, table, onDelete = 'NO ACTION' }) => ({ columns: Array.map(linking, rename), target: rename(table.name), key: Array.map(table.key, rename), onDelete }));
    const orders = [key, ...declared.filter(({ method }) => method === 'btree').map((index) => Array.takeWhile(index.keys, ({ casefold }) => !casefold).map(({ column }) => column))];
    const covering = linked.filter((reference) => !orders.some((order) => Equal.equals(Array.take(order, reference.columns.length), reference.columns)));
    const columns = Record.map<keyof F & string, F[keyof F & string], Column>(fields, (schema, field) => {
        const renamed = rename(field);
        const projected = options.projections?.[field];
        const makeColumn = (projection?: Option.Option.Value<Column['projection']>) =>
            Column.make(renamed, schema, { default: options.defaults?.[field], projection, renamedFrom: UndefinedOr.map(options.renamed?.[field], rename), generation: Array.countBy(retired, Equal.equals(renamed)), retype: options.retype?.includes(field) === true });
        if (projected === undefined) {
            return makeColumn();
        }
        return makeColumn('where' in projected ? Column.Projection.Where({ where: parseConditions(projected.where, rename) }) : Column.Projection.Path({ from: rename(projected.from), path: projected.path, jsonPath: ['$', ...projected.path.map((part) => JSON.stringify(part))].join('.') }));
    });
    return {
        renamedFrom: Option.map(Option.fromUndefinedOr(options.renamedFrom), rename),
        key,
        columns,
        indexes: [...declared, ...covering.map((reference) => ({ keys: Array.map(reference.columns, (column) => ({ column, casefold: false })), unique: false, include: [], where: [], method: 'btree' as const }))].map((index) => ({
            ...index,
            parts: [...index.keys.map(({ column }) => column), ...(index.method === 'btree' ? [] : [index.method])],
        })),
        references: linked,
        search: Option.map(Option.fromUndefinedOr(options.search), ({ columns: searched, tokenizer }) => ({ columns: Array.map(searched, (field): Column => columns[field]), tokenizer: tokenizer === 'trigram' ? { _tag: 'Trigram' as const } : { _tag: 'Words' as const, ...tokenizer } })),
        withoutRowid: options.withoutRowid === true,
        tenant: Option.map(Option.fromUndefinedOr(options.tenant), ({ column, setting }) => ({ column: columns[column], setting })),
        mergeTree: {
            expires: Option.map(Option.fromUndefinedOr(options.mergeTree?.expires), ({ column, after }) => ({ column: rename(column), after: Duration.fromInputUnsafe(after) })),
            version: Option.map(Option.fromUndefinedOr(options.mergeTree?.version), rename),
            codecs: Record.getSomes(Record.mapEntries(columns, ({ name }, field) => [name, Option.fromUndefinedOr(options.mergeTree?.codecs?.[field])])),
        },
        retired: { columns: retired, indexes: (options.retiredIndexes ?? []).map((parts) => parts.map(rename)) },
    };
};

// --- [QUERIES]

const encodeWire = (entry: Column) => (entry.kind === 'blob' ? Schema.encodeTo(Schema.NullOr(Schema.Uint8ArrayFromHex))(entry.schema) : entry.schema);
const encodeList = (entry: Column) => entry.pipe(encodeWire, Schema.NonEmptyArray, Schema.fromJsonString);
const compileQueries = <F extends Fields, O extends RelationOptions<F>>(relation: Relation<F, O>) => {
    const fragments = Engine.fragments(relation);
    const keyNames = new Set(relation.key);
    const keyFields: readonly string[] = Record.keys(Record.filter(relation.columns, ({ name }) => keyNames.has(name)));
    const pickKey = (row: Readonly<Record<string, unknown>>) => Record.fromIterableWith(keyFields, (field) => [field, row[field]]);
    const all = Object.values<Column>(relation.columns);
    const written = all.filter(({ projection }) => Option.isNone(projection));
    const keyed = written.filter(({ name }) => keyNames.has(name)).map(Struct.get('name'));
    const Batch = Schema.Array(Schema.Struct(Record.fromIterableWith(written, (entry) => [entry.name, encodeWire(entry)])));
    const Selection = Schema.Struct(Record.fromIterableWith(all, (entry) => [entry.name, Schema.optionalKey(Schema.Union([encodeList(entry), Schema.Struct({ not: encodeList(entry) })]))]));
    const SelectRequest = Schema.Struct({ where: Selection, order: Schema.Array(Schema.Union([Schema.String, Schema.Struct({ descending: Schema.String })])), limit: Schema.Option(Schema.Natural), per: Schema.Option(Schema.String) });
    const declared = Option.getOrUndefined(relation.options)?.documents;
    const documents =
        declared === undefined
            ? []
            : Array.filterMap(Record.toEntries(declared), ([field, forms]) => {
                  const entry = Option.getOrUndefined(Record.get(relation.columns, field));
                  if (forms === undefined || entry === undefined) {
                      return Result.failVoid;
                  }
                  const decodeCurrent = Schema.decodeUnknownEffect(entry.schema);
                  const decodeEarlier = Schema.decodeUnknownEffect(Schema.Union(forms));
                  const encodeCurrent = Schema.encodeUnknownEffect(entry.schema);
                  const upgrade = (row: Readonly<Record<string, unknown>>) =>
                      Effect.as(decodeCurrent(row[field]), row[field]).pipe(
                          Effect.catch(() => Effect.flatMap(decodeEarlier(row[field]), encodeCurrent)),
                          Effect.map((stored) => [field, stored] as const),
                      );
                  return Result.succeed(upgrade);
              });
    const upsert = SqlSchema.findAll({
        Request: Schema.Struct({ rows: Schema.fromJsonString(Batch.check(Schema.makeFilter((rows) => HashSet.size(HashSet.fromIterable(rows.map(Struct.pick(keyed)))) === rows.length, { expected: 'rows with distinct keys' }))), kept: Schema.Array(Schema.String) }),
        Result: Schema.Struct({ key: Schema.Struct(Record.filter(relation.schema.fields, (_, field) => keyed.includes(field))), inserted: Schema.BooleanFromBit }),
        execute: ({ rows, kept }) =>
            Effect.flatMap(fragments, (parts) =>
                parts.upsert(
                    rows,
                    written.filter(({ name }) => !(keyNames.has(name) || kept.includes(name))),
                ),
            ),
    });
    const executeSelect = Effect.fnUntraced(function* ({ where, order, limit, per }: typeof SelectRequest.Encoded) {
        const { sql, owner, prefix, reads, keys, where: matching } = yield* fragments;
        const columns = Array.filterMap(order, (entry) => {
            const descending = !Predicate.isString(entry);
            const column = Record.get(relation.columns, descending ? entry.descending : entry);
            return Option.isSome(column) ? Result.succeed({ name: column.value.name, direction: descending ? (['DESC'] as const) : ([] as const) }) : Result.failVoid;
        });
        const orderBy = (scope: Statement.Fragment) => sql.csv([...columns.map(({ name, direction }) => sql.join(' ', false)([sql`${scope}${sql(name)}`, ...direction])), keys(scope)]);
        const filter = matching(where);
        const base = sql`SELECT ${reads()} FROM ${owner} WHERE ${filter} ORDER BY ${orderBy(prefix)}`;
        const partition = Option.flatMap(per, (field) => Record.get(relation.columns, field));
        if (Option.isSome(limit) && Option.isSome(partition)) {
            const position = sql('#position');
            return yield* sql`SELECT ${reads(sql.literal('t.'))} FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY ${sql(partition.value.name)} ORDER BY ${orderBy(prefix)}) AS ${position} FROM ${owner} WHERE ${filter}) t WHERE t.${position} <= ${limit.value} ORDER BY ${sql.csv([sql`${sql.literal('t.')}${sql(partition.value.name)}`, orderBy(sql.literal('t.'))])}`;
        }
        return yield* Option.isSome(limit) ? sql`${base} LIMIT ${limit.value}` : base;
    });
    const executeDelete = (where: typeof Selection.Encoded) => Effect.flatMap(fragments, ({ sql, owner, reads, where: matching }) => sql`DELETE FROM ${owner} WHERE ${matching(where)} RETURNING ${reads()}`);
    const common = {
        pickKey,
        insert: SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: relation.schema, execute: (body) => Effect.flatMap(fragments, ({ reads, insert }) => insert(body, reads())) }),
        ensure: SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: relation.schema, execute: (body) => Effect.flatMap(fragments, (parts) => parts.ensure(body)) }),
        upsert,
        search: Option.map(relation.search, (searchable) =>
            SqlSchema.findAll({
                Request: Search,
                Result: Schema.Struct({ row: relation.schema, rank: Schema.Finite, highlight: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.fromJsonString, Schema.OptionFromNullOr) }),
                execute: ({ text, pattern, count, marks }) => Effect.flatMap(fragments, (parts) => parts.search(searchable, text, pattern, marks, count)),
            }),
        ),
    };
    if (Array.isReadonlyArrayEmpty(documents)) {
        return { ...common, select: SqlSchema.findAll({ Request: SelectRequest, Result: relation.schema, execute: executeSelect }), remove: SqlSchema.findAll({ Request: Selection, Result: relation.schema, execute: executeDelete }) };
    }
    const decode = Schema.decodeUnknownEffect(relation.schema);
    const selectRaw = SqlSchema.findAll({ Request: SelectRequest, Result: Row, execute: executeSelect });
    const deleteRaw = SqlSchema.findAll({ Request: Selection, Result: Row, execute: executeDelete });
    const readRow = Effect.fnUntraced(function* (row: Readonly<Record<string, unknown>>) {
        const direct = yield* Effect.result(decode(row));
        if (Result.isSuccess(direct)) {
            return Result.succeed({ row: direct.success, earlier: false });
        }
        const upgraded = yield* Effect.result(Effect.forEach(documents, (upgrade) => upgrade(row)));
        if (Result.isFailure(upgraded)) {
            yield* Effect.annotateLogs(Effect.logInfo('row left out of result, document decodes in no declared form', upgraded.failure), { table: relation.name, ...pickKey(row) });
            return Result.failVoid;
        }
        return Result.succeed({ row: yield* decode({ ...row, ...Record.fromEntries(upgraded.success) }), earlier: true });
    });
    return {
        ...common,
        select: Effect.fnUntraced(function* (request: typeof SelectRequest.Type) {
            const sql = yield* SqlClient.SqlClient;
            return yield* sql.withTransaction(
                Effect.gen(function* () {
                    const held = yield* Effect.flatMap(selectRaw(request), Effect.filterMapEffect(readRow));
                    const stale = held.filter(Struct.get('earlier')).map(Struct.get('row'));
                    if (Array.isReadonlyArrayNonEmpty(stale)) {
                        yield* upsert({ rows: stale, kept: [] });
                    }
                    return held.map(Struct.get('row'));
                }),
            );
        }),
        remove: (where: typeof Selection.Type) => deleteRaw(where).pipe(Effect.flatMap(Effect.filterMapEffect(readRow)), Effect.map(Array.map(Struct.get('row')))),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Relation };
