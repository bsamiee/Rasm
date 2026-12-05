import { Array, type Cause, Data, Duration, Effect, Equal, Filter, Function, HashMap, HashSet, Option, Predicate, Record, type RequestResolver, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, SqlResolver, SqlSchema } from 'effect/sql';
import { Column } from '#/column';
import { Engine } from '#/engine';

// --- [TYPES] ---------------------------------------------------------------------------

type IndexMethod = 'btree' | 'gin' | 'gist' | 'brin';
type Fields = Schema.Struct.Fields & Readonly<Record<PropertyKey, Column['schema']>>;
type Where<F extends Fields> = { readonly [K in keyof F & string]?: null | Array.NonEmptyReadonlyArray<Extract<F[K]['Encoded'], string | number>> | { readonly not: null | Array.NonEmptyReadonlyArray<Extract<F[K]['Encoded'], string | number>> } };
type NonNullKey<F extends Fields> = string extends keyof F ? string : { readonly [K in keyof F]: null extends F[K]['Encoded'] ? never : K }[keyof F] & string;
type Words = Readonly<{ configuration: string; filters: readonly string[]; tokenize: string }>;
type Tokenizer = Data.TaggedEnum<{ Trigram: object; Words: Words }>;
type TableOptions<F extends Fields> = Readonly<{
    key?: Array.NonEmptyReadonlyArray<NonNullKey<F>>;
    defaults?: { readonly [K in keyof F]?: Exclude<F[K]['Encoded'], Uint8Array | ArrayBuffer | readonly number[]> };
    generated?: Readonly<Partial<Record<keyof F & string, { readonly from: keyof F & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<F> }>>>;
    indexes?: readonly {
        readonly columns: Array.NonEmptyReadonlyArray<(keyof F & string) | { readonly casefold: keyof F & string }>;
        readonly unique?: true;
        readonly where?: Where<F>;
        readonly include?: readonly (keyof F & string)[];
        readonly method?: IndexMethod;
    }[];
    references?: readonly { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly table: Table; readonly onDelete?: typeof ReferentialAction.Type }[];
    search?: { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly tokenizer: 'trigram' | Words };
    withoutRowid?: true;
    tenant?: { readonly column: NonNullKey<F>; readonly setting: string };
    mergeTree?: { readonly expires?: { readonly column: NonNullKey<F>; readonly after: Duration.Input }; readonly version?: NonNullKey<F>; readonly codecs?: Readonly<Partial<Record<keyof F & string, Array.NonEmptyReadonlyArray<string>>>> };
    renamed?: Readonly<Partial<Record<keyof F & string, string>>>;
    renamedFrom?: string;
    retype?: readonly (keyof F & string)[];
    documents?: { readonly [K in keyof F]?: readonly Schema.Codec<F[K]['Type'], F[K]['Encoded']>[] };
    retired?: readonly string[];
    retiredIndexes?: readonly Array.NonEmptyReadonlyArray<string>[];
}>;
interface TableCapabilities {
    readonly key?: string;
    readonly generated?: string;
    readonly search?: true;
    readonly tenant?: string;
}
type KeyOf<F extends Fields, O extends TableOptions<F>> = O extends { readonly key: Array.NonEmptyReadonlyArray<infer K extends string> } ? K : 'id' & keyof F;
type CapabilitiesOf<F extends Fields, O extends TableOptions<F>> = { readonly key: KeyOf<F, O> } & (O extends { readonly generated: infer G } ? ([keyof G & string] extends [never] ? object : { readonly generated: keyof G & string }) : object) &
    (O extends { readonly search: NonNullable<TableOptions<F>['search']> } ? { readonly search: true } : object) &
    (O extends { readonly tenant: { readonly column: infer C extends NonNullKey<F> } } ? { readonly tenant: C } : object);
type GeneratedOf<C extends TableCapabilities> = C extends { readonly generated: infer G extends string } ? G : never;
type KeyRecord<F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }> = Schema.Struct.Type<Pick<F, C['key']>>;
type InsertRow<F extends Fields, C extends TableCapabilities> = Schema.Struct.Type<Omit<F, GeneratedOf<C>>>;
type RowPatch<F extends Fields, C extends TableCapabilities> = Partial<InsertRow<F, C>>;
type Selection<F extends Fields> = {
    readonly [K in keyof F & string]?:
        | Array.NonEmptyReadonlyArray<F[K]['Type']>
        | { readonly not: Array.NonEmptyReadonlyArray<F[K]['Type']> }
        | Readonly<{ readonly gt?: Exclude<F[K]['Type'], null>; readonly gte?: Exclude<F[K]['Type'], null>; readonly lt?: Exclude<F[K]['Type'], null>; readonly lte?: Exclude<F[K]['Type'], null>; readonly between?: readonly [Exclude<F[K]['Type'], null>, Exclude<F[K]['Type'], null>] }>;
};
type SelectParams<F extends Fields> = { readonly order?: readonly ((keyof F & string) | { readonly descending: keyof F & string })[] } & ({ readonly limit?: number; readonly offset?: number; readonly per?: never } | { readonly limit: number; readonly offset?: number; readonly per: keyof F & string });

// --- [MODELS] --------------------------------------------------------------------------

const ReferentialAction = Schema.Literals(['NO ACTION', 'RESTRICT', 'CASCADE', 'SET NULL', 'SET DEFAULT']);
const Row = Schema.Record(Schema.String, Schema.Unknown);
const ScalarWire = Schema.Union([Schema.String, Schema.Finite]);
const WireValue = Schema.NullOr(ScalarWire);
const CountRow = Schema.Struct({ count: Schema.Union([Schema.Int, Schema.FiniteFromString]) });
const ExistsRow = Schema.Struct({ present: Schema.Unknown });
const Search = Schema.Struct({ text: Schema.String, count: Schema.Natural, marks: Schema.Option(Schema.Struct({ open: Schema.String, close: Schema.String })) });
class Table<const Shape extends Fields = Fields, out Capabilities extends TableCapabilities = object> extends Data.Class<{
    readonly schema: Schema.Struct<Shape>;
    readonly name: string;
    readonly renamedFrom: Option.Option<string>;
    readonly key: Array.NonEmptyReadonlyArray<string>;
    readonly columns: Readonly<Record<keyof Shape & string, Column>>;
    readonly indexes: readonly {
        readonly keys: Array.NonEmptyReadonlyArray<{ readonly column: string; readonly casefold: boolean }>;
        readonly unique: boolean;
        readonly include: readonly string[];
        readonly where: ReturnType<typeof Column.Generated.Where>['where'];
        readonly method: IndexMethod;
        readonly parts: readonly string[];
    }[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string; readonly key: Array.NonEmptyReadonlyArray<string>; readonly onDelete: typeof ReferentialAction.Type }[];
    readonly search: Option.Option<{ readonly columns: Array.NonEmptyReadonlyArray<Column>; readonly tokenizer: Tokenizer }>;
    readonly withoutRowid: boolean;
    readonly tenant: Option.Option<{ readonly column: Column; readonly setting: string }>;
    readonly mergeTree: { readonly expires: Option.Option<{ readonly column: string; readonly after: Duration.Duration }>; readonly version: Option.Option<string>; readonly codecs: Readonly<Record<string, Array.NonEmptyReadonlyArray<string>>> };
    readonly retired: { readonly columns: readonly string[]; readonly indexes: readonly (readonly string[])[] };
}> {
    static readonly ReferentialAction = ReferentialAction;
    static readonly Tokenizer = Data.taggedEnum<Tokenizer>();
    static readonly make = <const F extends Fields, const O extends TableOptions<F> = object>(name: string, fields: F, ...[options]: 'id' extends NonNullKey<F> ? readonly [options?: O] : readonly [options: O & { readonly key: Array.NonEmptyReadonlyArray<NonNullKey<F>> }]): Table<F, CapabilitiesOf<F, O>> => {
        const declared: TableOptions<F> = options ?? {};
        const table = new Table<F, CapabilitiesOf<F, O>>({ schema: Schema.Struct(fields), name, ...define<F>(fields, declared, Function.identity) });
        const { documents = {}, ...rest } = declared;
        table.#spec = { name, options: rest, documents, rename: Function.identity };
        return table;
    };
    static readonly insert = Effect.fn('Table.insert')(<F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<InsertRow<F, C>>) => writeRows(table.name, table.#compiled.insert(rows)));
    static readonly upsert = Effect.fn('Table.upsert')(function* <F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<InsertRow<F, C>>, ...kept: readonly Exclude<keyof F & string, GeneratedOf<C>>[]) {
        const { upsert, pickKey } = table.#compiled;
        const offeredByKey = HashMap.fromIterable(rows.map((row) => [pickKey(row), row] as const));
        const written = yield* upsert({ rows, kept });
        const result = yield* Option.all(written.map(({ key, inserted }) => Option.map(HashMap.get(offeredByKey, key), (row) => ({ row, inserted })))).pipe(Effect.fromOption, Effect.orDie);
        yield* invalidateNonEmpty(table.name)(result);
        return result;
    });
    static readonly ensure = Effect.fn('Table.ensure')(<F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<InsertRow<F, C>>) => writeRows(table.name, table.#compiled.ensure(rows)));
    static readonly update = Effect.fn('Table.update')(<F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, where: Selection<F>, patch: RowPatch<F, C>) => table.#compiled.update({ where, patch }).pipe(Effect.tap(invalidateNonEmpty(table.name))));
    static readonly get = Effect.fn('Table.get')(<F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }>(table: Table<F, C>, key: KeyRecord<F, C>) => table.#compiled.get(key));
    static readonly select = Effect.fn('Table.select')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => table.#compiled.select(selectRequest(where, options)));
    static readonly count = Effect.fn('Table.count')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}) => table.#compiled.count(where));
    static readonly exists = Effect.fn('Table.exists')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}) => table.#compiled.exists(where));
    static readonly remove = Effect.fn('Table.remove')(<F extends Fields>(table: Table<F>, where: Selection<F>) => table.#compiled.remove(where).pipe(Effect.tap(invalidateNonEmpty(table.name))));
    static readonly stream = <F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => table.#compiled.stream(selectRequest(where, options));
    static readonly watch = <F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => Stream.unwrap(SqlClient.SqlClient.useSync((sql) => sql.reactive([table.name], Table.select(table, where, options))));
    static readonly search = Effect.fn('Table.search')(<F extends Fields, C extends TableCapabilities & { readonly search: true }>(table: Table<F, C>, text: string, limit: number, marks?: Option.Option.Value<(typeof Search.Type)['marks']>) =>
        table.#compiled.search.pipe(
            Effect.fromOption,
            Effect.orDie,
            Effect.flatMap((find) => find({ text, count: limit, marks: Option.fromUndefinedOr(marks) })),
        ),
    );
    static readonly resolver = <F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }>(
        table: Table<F, C>,
    ): RequestResolver.RequestResolver<SqlResolver.SqlRequest<KeyRecord<F, C>, Schema.Struct.Type<F>, SqlError.SqlError | Cause.NoSuchElementError | Schema.SchemaError, Engine | SqlClient.SqlClient | Schema.Struct<F>['DecodingServices']>> => table.#compiled.resolver;
    static readonly withTenant = Effect.fn('Table.withTenant')(function* <F extends Fields, C extends TableCapabilities & { readonly tenant: keyof F & string }, A, E, R>(table: Table<F, C>, id: F[C['tenant']]['Type'], effect: Effect.Effect<A, E, R>) {
        const { column, setting } = yield* table.tenant.pipe(Effect.fromOption, Effect.orDie);
        const encoded = yield* Schema.encodeEffect(column.schema)(id);
        return yield* Engine.tenant(setting, encoded, effect);
    });
    #spec: { readonly name: string; readonly options: Omit<TableOptions<Fields>, 'documents'>; readonly documents: Readonly<Record<string, readonly Schema.Codec<unknown, unknown>[] | undefined>>; readonly rename: (name: string) => string } | undefined;
    #queries: ReturnType<typeof compileQueries<Shape>> | undefined;
    readonly #renames = new WeakMap<(name: string) => string, Table<Shape, Capabilities>>();
    declare readonly '~capabilities': Capabilities;
    get #compiled() {
        return (this.#queries ??= compileQueries(this, this.#spec?.documents ?? {}));
    }
    get jsonPaths() {
        return Array.filterMap(
            Object.values<Column>(this.columns),
            Filter.fromPredicateOption(({ generated }) => Option.filter(generated, Column.Generated.$is('Path')).pipe(Option.map(Struct.get('jsonPath')))),
        );
    }
    rename(transform: (name: string) => string): Table<Shape, Capabilities> {
        return this.#renames.getOrInsertComputed(transform, (next) => {
            const spec = this.#spec ?? { name: this.name, options: {}, documents: {}, rename: Function.identity };
            const compose = Function.flow(spec.rename, next);
            const renamed = new Table<Shape, Capabilities>({ ...this, name: compose(spec.name), ...define(this.schema.fields, spec.options, compose) });
            renamed.#spec = { ...spec, rename: compose };
            return renamed;
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFINITIONS]

const parseConditions = (where: Where<Fields>, rename: (name: string) => string): ReturnType<typeof Column.Generated.Where>['where'] =>
    Record.collect(Record.filter(where, Predicate.isNotUndefined), (field, rule) => (rule !== null && 'not' in rule ? { column: rename(field), negated: true, values: Option.fromNullOr(rule.not) } : { column: rename(field), negated: false, values: Option.fromNullOr(rule) }));
const leadingColumns = (index: Table['indexes'][number]) => Array.takeWhile(index.keys, ({ casefold }) => !casefold).map(Struct.get('column'));
const defineIndex = ({ columns, unique, include = [], where = {}, method = 'btree' }: NonNullable<TableOptions<Fields>['indexes']>[number], rename: (name: string) => string): Table['indexes'][number] => {
    const keys = Array.map(columns, (entry) => (Predicate.isString(entry) ? { column: rename(entry), casefold: false } : { column: rename(entry.casefold), casefold: true }));
    return { keys, unique: unique === true, include: include.map(rename), where: parseConditions(where, rename), method, parts: [...keys.map(Struct.get('column')), ...(method === 'btree' ? [] : [method])] };
};
const defineIndexes = (key: Array.NonEmptyReadonlyArray<string>, declared: NonNullable<TableOptions<Fields>['indexes']>, foreignKeys: Table['references'], rename: (name: string) => string): Table['indexes'] => {
    const explicit = declared.map((spec) => defineIndex(spec, rename));
    const orders = [key, ...explicit.filter(({ method }) => method === 'btree').map(leadingColumns)];
    const implicit = foreignKeys
        .filter(({ columns }) => !orders.some((order) => Equal.equals(Array.take(order, columns.length), columns)))
        .map(({ columns }): Table['indexes'][number] => ({ keys: Array.map(columns, (column) => ({ column, casefold: false })), unique: false, include: [], where: [], method: 'btree', parts: columns }));
    return [...explicit, ...implicit];
};
const define = <F extends Fields>(fields: F, options: Omit<TableOptions<F>, 'documents'>, rename: (name: string) => string) => {
    const key = Array.map(options.key ?? Array.make('id'), rename);
    const retired = (options.retired ?? []).map(rename);
    const retypes = new Set(options.retype);
    const foreignKeys = (options.references ?? []).map(({ columns: linking, table, onDelete = 'NO ACTION' }): Table['references'][number] => {
        const referenced = rename === Function.identity ? table : table.rename(rename);
        return { columns: Array.map(linking, rename), target: referenced.name, key: referenced.key, onDelete };
    });
    const declaredGenerated: Readonly<Record<string, NonNullable<TableOptions<Fields>['generated']>[string] | undefined>> = options.generated ?? {};
    const generatedColumns = Record.filterMap(
        declaredGenerated,
        Filter.map(Filter.fromPredicate(Predicate.isNotUndefined<NonNullable<TableOptions<Fields>['generated']>[string] | undefined>), (spec) =>
            'where' in spec ? Column.Generated.Where({ where: parseConditions(spec.where, rename) }) : Column.Generated.Path({ from: rename(spec.from), path: spec.path, jsonPath: ['$', ...spec.path.map((part) => JSON.stringify(part))].join('.') }),
        ),
    );
    const columns = Record.map<keyof F & string, F[keyof F & string], Column>(fields, (schema, field) => {
        const renamed = rename(field);
        return Column.make(renamed, schema, { default: options.defaults?.[field], generated: generatedColumns[field], renamedFrom: UndefinedOr.map(options.renamed?.[field], rename), generation: Array.countBy(retired, Equal.equals(renamed)), retype: retypes.has(field) });
    });
    return {
        renamedFrom: Option.map(Option.fromUndefinedOr(options.renamedFrom), rename),
        key,
        columns,
        indexes: defineIndexes(key, options.indexes ?? [], foreignKeys, rename),
        references: foreignKeys,
        search: Option.map(Option.fromUndefinedOr(options.search), ({ columns: searched, tokenizer }) => ({
            columns: Array.map(searched, (field): Column => columns[field]),
            tokenizer: tokenizer === 'trigram' ? Table.Tokenizer.Trigram() : Table.Tokenizer.Words({ configuration: tokenizer.configuration, filters: tokenizer.filters, tokenize: tokenizer.tokenize }),
        })),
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

const invalidate = (name: string) => Effect.flatMap(Effect.serviceOption(Reactivity.Reactivity), Option.match({ onNone: () => Effect.void, onSome: (reactivity) => reactivity.invalidate([name]) }));
const invalidateNonEmpty = (name: string) => (rows: readonly unknown[]) => (Array.isReadonlyArrayNonEmpty(rows) ? invalidate(name) : Effect.void);
const writeRows = <A, E, R>(name: string, effect: Effect.Effect<A, E | Cause.NoSuchElementError, R>) => effect.pipe(Effect.catchTag('NoSuchElementError', Effect.die), Effect.tap(invalidate(name)));
const selectRequest = <F extends Fields>(where: Selection<F>, { order = [], limit, offset, per }: SelectParams<F>) => ({
    where,
    order,
    limit: Option.fromUndefinedOr(limit),
    offset: Option.fromUndefinedOr(offset),
    per: Option.fromUndefinedOr(per),
});
const encodeWire = (entry: Column) => (entry.kind === 'blob' ? Schema.encodeTo(Schema.NullOr(Schema.Uint8ArrayFromHex))(entry.schema) : Schema.encodeTo(WireValue)(entry.schema));
const fieldSelectionSchema = (wire: ReturnType<typeof encodeWire>) => {
    const list = wire.pipe(Schema.NonEmptyArray, Schema.fromJsonString);
    const bound = Schema.encodeTo(ScalarWire)(wire);
    const range = Schema.Struct({ gt: Schema.optionalKey(bound), gte: Schema.optionalKey(bound), lt: Schema.optionalKey(bound), lte: Schema.optionalKey(bound), between: Schema.optionalKey(Schema.Tuple([bound, bound])) }).check(
        Schema.makeFilter((bounds) => Object.values(bounds).some(Predicate.isNotUndefined), { expected: 'at least one range bound' }),
    );
    return Schema.optionalKey(Schema.Union([list, Schema.Struct({ not: list }), range]));
};
const resolveOrder = (columns: Table['columns'], order: readonly (string | { readonly descending: string })[]) =>
    Array.filterMap(
        order,
        Filter.fromPredicateOption((entry) => {
            const descending = !Predicate.isString(entry);
            return Option.map(Record.get(columns, descending ? entry.descending : entry), ({ name }) => ({ name, descending }));
        }),
    );
const keyWhere = (keyNames: readonly string[], keyValues: readonly Readonly<Record<string, unknown>>[]) => Record.fromIterableWith(keyNames, (column) => [column, JSON.stringify(Array.dedupe(keyValues.map(Struct.get(column))))]);
const buildSelect = (
    columns: Table['columns'],
    parts: Effect.Success<ReturnType<typeof Engine.fragments>>,
    { where, order, limit, offset, per }: { readonly where: Parameters<Effect.Success<ReturnType<typeof Engine.fragments>>['count']>[0]; readonly order: readonly (string | { readonly descending: string })[]; readonly limit: Option.Option<number>; readonly offset: Option.Option<number>; readonly per: Option.Option<string> },
) => parts.select({ where, order: resolveOrder(columns, order), limit, offset, per: Option.flatMap(per, (field) => Option.map(Record.get(columns, field), Struct.get('name'))) });
const compileSchemas = <F extends Fields>(table: Table<F, TableCapabilities>) => {
    const keyNames = new Set(table.key);
    const keyFields: readonly string[] = Record.keys(Record.filter(table.columns, ({ name }) => keyNames.has(name)));
    const keyFieldSet = new Set(keyFields);
    const pickKey = Struct.pick<Readonly<Record<string, unknown>>, readonly string[]>(keyFields);
    const wired = Record.toEntries(table.columns).map(([field, entry]: readonly [string, Column]) => ({ field, entry, wire: encodeWire(entry) }));
    const writableEntries = wired.filter(({ entry }) => Option.isNone(entry.generated));
    const keyEntries = wired.filter(({ field }) => keyFieldSet.has(field));
    const keyColumnNames = keyEntries.map(({ entry }) => entry.name);
    const writableKeyMap = Record.fromIterableWith(writableEntries, ({ field, entry }) => [field, entry.name]);
    const fieldName = Schema.Literals(Record.keys(table.columns));
    const Batch = Schema.Array(Schema.Struct(Record.fromIterableWith(writableEntries, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(writableKeyMap)));
    const DistinctBatch = Batch.check(Schema.makeFilter((rows) => HashSet.size(HashSet.fromIterable(rows.map(pickKey))) === rows.length, { expected: 'rows with distinct keys' }));
    const Key = Schema.Struct(Record.fromIterableWith(keyEntries, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(Record.fromIterableWith(keyEntries, ({ field, entry }) => [field, entry.name])));
    const PatchSchema = Schema.Struct(Record.fromIterableWith(writableEntries, ({ field, wire }) => [field, Schema.optionalKey(wire)]))
        .check(Schema.makeFilter((patch) => Object.values(patch).some(Predicate.isNotUndefined), { expected: 'at least one field to update' }))
        .pipe(Schema.encodeKeys(writableKeyMap));
    const SelectionSchema = Schema.Struct(Record.fromIterableWith(wired, ({ field, wire }) => [field, fieldSelectionSchema(wire)])).pipe(Schema.encodeKeys(Record.fromIterableWith(wired, ({ field, entry }) => [field, entry.name])));
    const SelectRequest = Schema.Struct({ where: SelectionSchema, order: Schema.Array(Schema.Union([fieldName, Schema.Struct({ descending: fieldName })])), limit: Schema.Option(Schema.Natural), offset: Schema.Option(Schema.Natural), per: Schema.Option(fieldName) });
    const UpdateRequest = Schema.Struct({ where: SelectionSchema, patch: PatchSchema });
    const UpsertRequest = Schema.Struct({ rows: Schema.fromJsonString(DistinctBatch), kept: Schema.Array(Schema.String) });
    const UpsertResult = Schema.Struct({ key: Schema.Struct(Record.filter(table.schema.fields, (_, field) => keyFieldSet.has(field))), inserted: Schema.BooleanFromBit });
    return { keyFieldSet, keyColumnNames, pickKey, writableEntries, Batch, Key, SelectionSchema, SelectRequest, UpdateRequest, UpsertRequest, UpsertResult };
};
const compileDocumentCodecs = (columns: Table['columns'], declaredDocuments: Readonly<Record<string, readonly Schema.Codec<unknown, unknown>[] | undefined>>) => {
    const codecs = Record.filterMap(declaredDocuments, (forms, field) => {
        if (forms === undefined || Array.isReadonlyArrayEmpty(forms)) {
            return Result.failVoid;
        }
        return Option.match(Record.get(columns, field), {
            onNone: () => Result.failVoid,
            onSome: ({ schema }) => Result.succeed(Function.flow(Schema.decodeUnknownEffect(Schema.Union([schema, ...forms])), Effect.flatMap(Schema.encodeUnknownEffect(schema)))),
        });
    });
    return Record.isEmptyRecord(codecs) ? Option.none() : Option.some(codecs);
};
const upgradeRow = Effect.fnUntraced(function* <F extends Fields>(
    tableName: string,
    documents: Readonly<Record<string, (value: unknown) => Effect.Effect<unknown, Schema.SchemaError>>>,
    decodeRow: (row: unknown) => Effect.Effect<Schema.Struct.Type<F>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']>,
    pickKey: (row: Readonly<Record<string, unknown>>) => Readonly<Record<string, unknown>>,
    row: SqlConnection.Row,
): Effect.fn.Return<Result.Result<{ readonly raw: SqlConnection.Row; readonly row: Schema.Struct.Type<F>; readonly upgraded: boolean }, void>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']> {
    const direct = yield* Effect.result(decodeRow(row));
    if (Result.isSuccess(direct)) {
        return Result.succeed({ raw: row, row: direct.success, upgraded: false });
    }
    const migrated = yield* Effect.result(Effect.all(Record.map(documents, (upgrade, field) => upgrade(row[field]))));
    if (Result.isFailure(migrated)) {
        yield* Effect.annotateLogs(Effect.logInfo('row skipped: document matches no declared schema', migrated.failure), { table: tableName, ...pickKey(row) });
        return Result.failVoid;
    }
    const merged = { ...row, ...migrated.success };
    return Result.succeed({ raw: merged, row: yield* decodeRow(merged), upgraded: true });
});
const compileQueries = <F extends Fields>(table: Table<F, TableCapabilities>, declaredDocuments: Readonly<Record<string, readonly Schema.Codec<unknown, unknown>[] | undefined>>) => {
    const fragments = Engine.fragments(table);
    const { keyFieldSet, keyColumnNames, pickKey, writableEntries, Batch, Key, SelectionSchema, SelectRequest, UpdateRequest, UpsertRequest, UpsertResult } = compileSchemas(table);
    const decodeRow = Schema.decodeUnknownEffect(table.schema);
    const encodeSelect = Schema.encodeEffect(SelectRequest);
    const upgrader = Option.map(compileDocumentCodecs(table.columns, declaredDocuments), (documents) => (row: SqlConnection.Row) => upgradeRow(table.name, documents, decodeRow, pickKey, row));
    const upsert = SqlSchema.findAll({
        Request: UpsertRequest,
        Result: UpsertResult,
        execute: ({ rows, kept }) => {
            const updated = Array.filterMap(writableEntries, ({ field, entry }) => (keyFieldSet.has(field) || kept.includes(field) ? Result.failVoid : Result.succeed(entry)));
            return Effect.flatMap(fragments, (parts) => parts.upsert(rows, updated));
        },
    });
    const executeSelect = (request: typeof SelectRequest.Encoded) => Effect.flatMap(fragments, (parts) => buildSelect(table.columns, parts, request));
    const executeGet = (key: typeof Key.Encoded) => Effect.flatMap(fragments, (parts) => parts.select({ where: keyWhere(keyColumnNames, [key]), order: [], limit: Option.some(1), offset: Option.none(), per: Option.none() }));
    const executeUpdate = ({ where, patch }: typeof UpdateRequest.Encoded) => Effect.flatMap(fragments, (parts) => parts.update(where, patch));
    const executeDelete = (where: typeof SelectionSchema.Encoded) => Effect.flatMap(fragments, (parts) => parts.remove(where));
    const persistUpgraded = Effect.fnUntraced(function* (rows: readonly SqlConnection.Row[], upgrade: Option.Option.Value<typeof upgrader>) {
        const decoded = yield* Effect.filterMapEffect(rows, upgrade);
        const migrated = Array.filterMap(decoded, ({ upgraded, row }) => (upgraded ? Result.succeed(row) : Result.failVoid));
        if (Array.isReadonlyArrayNonEmpty(migrated)) {
            yield* upsert({ rows: migrated, kept: [] });
        }
        return decoded.map(Struct.get('row'));
    });
    const decodeUpgraded = (rows: readonly SqlConnection.Row[], upgrade: Option.Option.Value<typeof upgrader>) => Effect.map(Effect.filterMapEffect(rows, upgrade), Array.map(Struct.get('row')));
    const queryAll = <Req extends Schema.Constraint, E, R, E2, R2>(Request: Req, execute: (request: Req['Encoded']) => Effect.Effect<readonly SqlConnection.Row[], E, R>, onRows: (rows: readonly SqlConnection.Row[], upgrade: Option.Option.Value<typeof upgrader>) => Effect.Effect<Schema.Struct.Type<F>[], E2, R2>) => {
        if (Option.isNone(upgrader)) {
            return SqlSchema.findAll({ Request, Result: table.schema, execute });
        }
        const upgrade = upgrader.value;
        return Function.flow(
            SqlSchema.findAll({ Request, Result: Row, execute }),
            Effect.flatMap((rows) => onRows(rows, upgrade)),
        );
    };
    const openStream = Effect.fnUntraced(function* (request: typeof SelectRequest.Type) {
        const encoded = yield* encodeSelect(request);
        const parts = yield* fragments;
        const statement = buildSelect(table.columns, parts, encoded);
        const source = parts.streaming ? statement.stream : Stream.fromIterableEffect(statement);
        return Option.isSome(upgrader) ? Stream.filterMapEffect(source, Function.flow(upgrader.value, Effect.map(Result.map(Struct.get('row'))))) : Stream.mapEffect(source, (row) => decodeRow(row));
    });
    const batchGet = Effect.fnUntraced(function* (requests: Array.NonEmptyReadonlyArray<Readonly<Record<string, unknown>>>): Effect.fn.Return<readonly SqlConnection.Row[], SqlError.SqlError | Schema.SchemaError, Engine | SqlClient.SqlClient | Schema.Struct<F>['DecodingServices']> {
        const parts = yield* fragments;
        const raw = yield* parts.select({ where: keyWhere(keyColumnNames, requests), order: [], limit: Option.none(), offset: Option.none(), per: Option.none() });
        return Option.isSome(upgrader) ? yield* Effect.filterMapEffect(raw, Function.flow(upgrader.value, Effect.map(Result.map(Struct.get('raw'))))) : raw;
    });
    return {
        pickKey,
        insert: SqlSchema.findNonEmpty({ Request: Batch, Result: table.schema, execute: (encoded) => Effect.flatMap(fragments, (parts) => parts.insert(JSON.stringify(encoded), encoded)) }),
        ensure: SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: table.schema, execute: (body) => Effect.flatMap(fragments, (parts) => parts.ensure(body)) }),
        upsert,
        get: Option.isNone(upgrader) ? SqlSchema.findOneOption({ Request: Key, Result: table.schema, execute: executeGet }) : Function.flow(queryAll(Key, executeGet, persistUpgraded), Effect.map(Array.head)),
        select: queryAll(SelectRequest, executeSelect, persistUpgraded),
        update: queryAll(UpdateRequest, executeUpdate, decodeUpgraded),
        remove: queryAll(SelectionSchema, executeDelete, decodeUpgraded),
        count: Function.flow(SqlSchema.findOne({ Request: SelectionSchema, Result: CountRow, execute: (where) => Effect.flatMap(fragments, (parts) => parts.count(where)) }), Effect.catchTag('NoSuchElementError', Effect.die), Effect.map(Struct.get('count'))),
        exists: Function.flow(SqlSchema.findOneOption({ Request: SelectionSchema, Result: ExistsRow, execute: (where) => Effect.flatMap(fragments, (parts) => parts.exists(where)) }), Effect.map(Option.isSome)),
        stream: Function.flow(openStream, Stream.unwrap),
        resolver: SqlResolver.findById({ Id: Key, Result: table.schema, ResultId: pickKey, execute: batchGet }),
        search: Option.map(table.search, (searchable) =>
            SqlSchema.findAll({
                Request: Search,
                Result: Schema.Struct({ row: table.schema, rank: Schema.Finite, highlight: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.fromJsonString, Schema.OptionFromNullOr) }),
                execute: ({ text, count, marks }) => Effect.flatMap(fragments, (parts) => parts.search(searchable, text, marks, count)),
            }),
        ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Table };
