import { Array, type Cause, Data, Duration, Effect, Equal, Filter, Function, HashMap, HashSet, Option, Predicate, Record, type RequestResolver, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, SqlResolver, SqlSchema } from 'effect/sql';
import { Column } from '#/column';
import { Engine } from '#/engine';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Schema.Struct.Fields & Readonly<Record<PropertyKey, Column['schema']>>;
type Where<F extends Fields> = { readonly [K in keyof F & string]?: null | Array.NonEmptyReadonlyArray<Extract<F[K]['Encoded'], string | number>> | { readonly not: null | Array.NonEmptyReadonlyArray<Extract<F[K]['Encoded'], string | number>> } };
type Present<F extends Fields> = string extends keyof F ? string : { readonly [K in keyof F]: null extends F[K]['Encoded'] ? never : K }[keyof F] & string;
type Words = Readonly<{ configuration: string; filters: readonly string[]; tokenize: string }>;
type Tokenizer = Data.TaggedEnum<{ Trigram: object; Words: Words }>;
type TableOptions<F extends Fields> = Readonly<{
    key?: Array.NonEmptyReadonlyArray<Present<F>>;
    defaults?: { readonly [K in keyof F]?: Exclude<F[K]['Encoded'], Uint8Array | readonly number[]> };
    generated?: Readonly<Partial<Record<keyof F & string, { readonly from: keyof F & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<F> }>>>;
    indexes?: readonly {
        readonly columns: Array.NonEmptyReadonlyArray<(keyof F & string) | { readonly casefold: keyof F & string }>;
        readonly unique?: true;
        readonly where?: Where<F>;
        readonly include?: readonly (keyof F & string)[];
        readonly method?: typeof IndexMethod.Type;
    }[];
    references?: readonly { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly table: Table; readonly onDelete?: typeof ReferentialAction.Type }[];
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
interface TableCapabilities {
    readonly key?: string;
    readonly generated?: string;
    readonly search?: true;
    readonly tenant?: string;
}
type KeyOf<F extends Fields, O extends TableOptions<F>> = O extends { readonly key: Array.NonEmptyReadonlyArray<infer K extends string> } ? K : 'id' & keyof F;
type CapabilitiesOf<F extends Fields, O extends TableOptions<F>> = { readonly key: KeyOf<F, O> } & (O extends { readonly generated: infer G } ? ([keyof G & string] extends [never] ? object : { readonly generated: keyof G & string }) : object) &
    (O extends { readonly search: NonNullable<TableOptions<F>['search']> } ? { readonly search: true } : object) &
    (O extends { readonly tenant: { readonly column: infer C extends Present<F> } } ? { readonly tenant: C } : object);
type GeneratedOf<C extends TableCapabilities> = C extends { readonly generated: infer G extends string } ? G : never;
type KeyRecord<F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }> = Schema.Struct.Type<Pick<F, C['key']>>;
type Written<F extends Fields, C extends TableCapabilities> = Schema.Struct.Type<Omit<F, GeneratedOf<C>>>;
type Patch<F extends Fields, C extends TableCapabilities> = Partial<Written<F, C>>;
type RangePredicate<T> = Readonly<{
    readonly gt?: Exclude<T, null>;
    readonly gte?: Exclude<T, null>;
    readonly lt?: Exclude<T, null>;
    readonly lte?: Exclude<T, null>;
    readonly between?: readonly [Exclude<T, null>, Exclude<T, null>];
}>;
type Selection<F extends Fields> = { readonly [K in keyof F & string]?: Array.NonEmptyReadonlyArray<F[K]['Type']> | { readonly not: Array.NonEmptyReadonlyArray<F[K]['Type']> } | RangePredicate<F[K]['Type']> };
type SelectParams<F extends Fields> = { readonly order?: readonly ((keyof F & string) | { readonly descending: keyof F & string })[] } & ({ readonly limit?: number; readonly offset?: number; readonly per?: never } | { readonly limit: number; readonly offset?: number; readonly per: keyof F & string });
interface TableOrigin {
    readonly name: string;
    readonly options: Omit<TableOptions<Fields>, 'documents'>;
    readonly documents: Readonly<Record<string, readonly Schema.Codec<unknown, unknown>[] | undefined>>;
    readonly rename: (name: string) => string;
}
type TableFragments = ReturnType<typeof Engine.fragments>;
type ResolvedFragments = Effect.Success<TableFragments>;
type WiredColumn = Readonly<{ field: string; entry: Column; wire: ReturnType<typeof encodeWire> }>;
type DocumentCodecs = Readonly<Record<string, (value: unknown) => Effect.Effect<unknown, Schema.SchemaError>>>;
interface UpgradedRow<F extends Fields> {
    readonly raw: SqlConnection.Row;
    readonly row: Schema.Struct.Type<F>;
    readonly earlier: boolean;
}
type RowUpgrader<F extends Fields> = (row: SqlConnection.Row) => Effect.Effect<Result.Result<UpgradedRow<F>, void>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']>;
interface EncodedSelect {
    readonly where: Parameters<ResolvedFragments['where']>[0];
    readonly order: readonly (string | { readonly descending: string })[];
    readonly limit: Option.Option<number>;
    readonly offset: Option.Option<number>;
    readonly per: Option.Option<string>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const origins = new WeakMap<object, TableOrigin>();

// --- [MODELS] --------------------------------------------------------------------------

const IndexMethod = Schema.Literals(['btree', 'gin', 'gist', 'brin']);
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
        readonly method: typeof IndexMethod.Type;
        readonly parts: readonly string[];
    }[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string; readonly key: Array.NonEmptyReadonlyArray<string>; readonly onDelete: typeof ReferentialAction.Type }[];
    readonly search: Option.Option<{ readonly columns: Array.NonEmptyReadonlyArray<Column>; readonly tokenizer: Tokenizer }>;
    readonly withoutRowid: boolean;
    readonly tenant: Option.Option<{ readonly column: Column; readonly setting: string }>;
    readonly mergeTree: { readonly expires: Option.Option<{ readonly column: string; readonly after: Duration.Duration }>; readonly version: Option.Option<string>; readonly codecs: Readonly<Record<string, Array.NonEmptyReadonlyArray<string>>> };
    readonly retired: { readonly columns: readonly string[]; readonly indexes: readonly (readonly string[])[] };
}> {
    static readonly IndexMethod = IndexMethod;
    static readonly ReferentialAction = ReferentialAction;
    static readonly Tokenizer = Data.taggedEnum<Tokenizer>();
    static readonly make = <const F extends Fields, const O extends TableOptions<F> = object>(name: string, fields: F, ...[options]: 'id' extends Present<F> ? readonly [options?: O] : readonly [options: O & { readonly key: Array.NonEmptyReadonlyArray<Present<F>> }]): Table<F, CapabilitiesOf<F, O>> => {
        const declared: TableOptions<F> = options ?? {};
        const table = new Table<F, CapabilitiesOf<F, O>>({ schema: Schema.Struct(fields), name, ...define<F>(fields, declared, Function.identity) });
        const { documents = {}, ...rest } = declared;
        origins.set(table, { name, options: rest, documents, rename: Function.identity });
        return table;
    };
    static readonly insert = Effect.fn('Table.insert')(<F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<Written<F, C>>) =>
        table
            .#queries(table)
            .insert(rows)
            .pipe(Effect.catchTag('NoSuchElementError', Effect.die), Effect.tap(invalidate(table.name))),
    );
    static readonly upsert = Effect.fn('Table.upsert')(function* <F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<Written<F, C>>, ...kept: readonly Exclude<keyof F & string, GeneratedOf<C>>[]) {
        const { upsert, pickKey } = table.#queries(table);
        const offered = HashMap.fromIterable(rows.map((row) => [pickKey(row), row] as const));
        const written = yield* upsert({ rows, kept });
        const result = yield* Option.all(written.map(({ key, inserted }) => Option.all({ row: HashMap.get(offered, key), inserted: Option.some(inserted) }))).pipe(Effect.fromOption, Effect.orDie);
        yield* invalidateNonEmpty(table.name)(result);
        return result;
    });
    static readonly ensure = Effect.fn('Table.ensure')(<F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<Written<F, C>>) =>
        table
            .#queries(table)
            .ensure(rows)
            .pipe(Effect.catchTag('NoSuchElementError', Effect.die), Effect.tap(invalidate(table.name))),
    );
    static readonly update = Effect.fn('Table.update')(<F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, where: Selection<F>, patch: Patch<F, C>) =>
        table
            .#queries(table)
            .update({ where, patch })
            .pipe(Effect.tap(invalidateNonEmpty(table.name))),
    );
    static readonly get = Effect.fn('Table.get')(<F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }>(table: Table<F, C>, key: KeyRecord<F, C>) => table.#queries(table).get(key));
    static readonly select = Effect.fn('Table.select')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}, { order = [], limit, offset, per }: SelectParams<F> = {}) =>
        table.#queries(table).select({ where, order, limit: Option.fromUndefinedOr(limit), offset: Option.fromUndefinedOr(offset), per: Option.fromUndefinedOr(per) }),
    );
    static readonly count = Effect.fn('Table.count')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}) => table.#queries(table).count(where));
    static readonly exists = Effect.fn('Table.exists')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}) => table.#queries(table).exists(where));
    static readonly remove = Effect.fn('Table.remove')(<F extends Fields>(table: Table<F>, where: Selection<F>) =>
        table
            .#queries(table)
            .remove(where)
            .pipe(Effect.tap(invalidateNonEmpty(table.name))),
    );
    static readonly stream = <F extends Fields>(table: Table<F>, where: Selection<F> = {}, { order = [], limit, offset, per }: SelectParams<F> = {}) => table.#queries(table).stream({ where, order, limit: Option.fromUndefinedOr(limit), offset: Option.fromUndefinedOr(offset), per: Option.fromUndefinedOr(per) });
    static readonly watch = <F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => Stream.unwrap(SqlClient.SqlClient.useSync((sql) => sql.reactive([table.name], Table.select(table, where, options))));
    static readonly search = Effect.fn('Table.search')(<F extends Fields, C extends TableCapabilities & { readonly search: true }>(table: Table<F, C>, text: string, limit: number, marks?: Option.Option.Value<(typeof Search.Type)['marks']>) =>
        table.#queries(table).search.pipe(
            Effect.fromOption,
            Effect.orDie,
            Effect.flatMap((find) => find({ text, count: limit, marks: Option.fromUndefinedOr(marks) })),
        ),
    );
    static readonly resolver = <F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }>(
        table: Table<F, C>,
    ): RequestResolver.RequestResolver<SqlResolver.SqlRequest<KeyRecord<F, C>, Schema.Struct.Type<F>, SqlError.SqlError | Cause.NoSuchElementError | Schema.SchemaError, Engine | SqlClient.SqlClient | Schema.Struct<F>['DecodingServices']>> => table.#queries(table).resolver;
    static readonly withTenant = Effect.fn('Table.withTenant')(function* <F extends Fields, C extends TableCapabilities & { readonly tenant: keyof F & string }, A, E, R>(table: Table<F, C>, id: F[C['tenant']]['Type'], effect: Effect.Effect<A, E, R>) {
        const { column, setting } = yield* table.tenant.pipe(Effect.fromOption, Effect.orDie);
        const encoded = yield* Schema.encodeEffect(column.schema)(id);
        return yield* Engine.tenant(setting, encoded, effect);
    });
    readonly #queries = Function.memoize((_: object) => compileQueries(this));
    readonly #renamed = Function.memoize((transform: (name: string) => string) => {
        const origin = origins.get(this) ?? { name: this.name, options: {}, documents: {}, rename: Function.identity };
        const compose = Function.flow(origin.rename, transform);
        const renamed = new Table<Shape, Capabilities>({ ...this, name: compose(origin.name), ...define(this.schema.fields, origin.options, compose) });
        origins.set(renamed, { ...origin, rename: compose });
        return renamed;
    });
    declare readonly '~capabilities': Capabilities;
    get jsonPaths() {
        return Array.filterMap(
            Object.values<Column>(this.columns),
            Filter.fromPredicateOption(({ generated }) => Option.filter(generated, Column.Generated.$is('Path')).pipe(Option.map(Struct.get('jsonPath')))),
        );
    }
    rename(transform: (name: string) => string): Table<Shape, Capabilities> {
        return this.#renamed(transform);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFINITIONS]

const parseConditions = (where: Where<Fields>, rename: (name: string) => string): ReturnType<typeof Column.Generated.Where>['where'] =>
    Record.collect(Record.filter(where, Predicate.isNotUndefined), (field, rule) => (rule !== null && 'not' in rule ? { column: rename(field), negated: true, values: Option.fromNullOr(rule.not) } : { column: rename(field), negated: false, values: Option.fromNullOr(rule) }));
const leadingColumns = (index: Table['indexes'][number]) => Array.takeWhile(index.keys, ({ casefold }) => !casefold).map(Struct.get('column'));
const isPrefixCovered = (orders: readonly (readonly string[])[], columns: readonly string[]) => orders.some((order) => Equal.equals(Array.take(order, columns.length), columns));
const defineIndex = ({ columns, unique, include = [], where = {}, method = 'btree' }: NonNullable<TableOptions<Fields>['indexes']>[number], rename: (name: string) => string): Table['indexes'][number] => {
    const keys = Array.map(columns, (entry) => (Predicate.isString(entry) ? { column: rename(entry), casefold: false } : { column: rename(entry.casefold), casefold: true }));
    return { keys, unique: unique === true, include: include.map(rename), where: parseConditions(where, rename), method, parts: [...keys.map(Struct.get('column')), ...(method === 'btree' ? [] : [method])] };
};
const implicitIndex = (columns: Array.NonEmptyReadonlyArray<string>): Table['indexes'][number] => ({
    keys: Array.map(columns, (column) => ({ column, casefold: false })),
    unique: false,
    include: [],
    where: [],
    method: 'btree',
    parts: columns,
});
const defineIndexes = (key: Array.NonEmptyReadonlyArray<string>, declared: NonNullable<TableOptions<Fields>['indexes']>, foreignKeys: Table['references'], rename: (name: string) => string): Table['indexes'] => {
    const explicit = declared.map((spec) => defineIndex(spec, rename));
    const orders = [key, ...explicit.filter(({ method }) => method === 'btree').map(leadingColumns)];
    const implicit = foreignKeys.filter(({ columns }) => !isPrefixCovered(orders, columns)).map(({ columns }) => implicitIndex(columns));
    return [...explicit, ...implicit];
};
const defineReference = ({ columns: linking, table, onDelete = 'NO ACTION' }: NonNullable<TableOptions<Fields>['references']>[number], rename: (name: string) => string): Table['references'][number] => {
    const referenced = rename === Function.identity ? table : table.rename(rename);
    return { columns: Array.map(linking, rename), target: referenced.name, key: referenced.key, onDelete };
};
const defineGenerated = (spec: NonNullable<NonNullable<TableOptions<Fields>['generated']>[string]>, rename: (name: string) => string) =>
    'where' in spec ? Column.Generated.Where({ where: parseConditions(spec.where, rename) }) : Column.Generated.Path({ from: rename(spec.from), path: spec.path, jsonPath: ['$', ...spec.path.map((part) => JSON.stringify(part))].join('.') });
const defineSearch = <F extends Fields>({ columns: searched, tokenizer }: NonNullable<TableOptions<F>['search']>, columns: Readonly<Record<keyof F & string, Column>>) => ({
    columns: Array.map(searched, (field): Column => columns[field]),
    tokenizer: tokenizer === 'trigram' ? Table.Tokenizer.Trigram() : Table.Tokenizer.Words(tokenizer),
});
const define = <F extends Fields>(fields: F, options: Omit<TableOptions<F>, 'documents'>, rename: (name: string) => string) => {
    const key = Array.map(options.key ?? Array.make('id'), rename);
    const retired = (options.retired ?? []).map(rename);
    const retypes = new Set(options.retype);
    const foreignKeys = (options.references ?? []).map((reference) => defineReference(reference, rename));
    const declaredGenerated: Readonly<Record<string, NonNullable<TableOptions<Fields>['generated']>[string]>> = options.generated ?? {};
    const generatedColumns = Record.filterMap(declaredGenerated, (spec) => (spec === undefined ? Result.failVoid : Result.succeed(defineGenerated(spec, rename))));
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
        search: Option.map(Option.fromUndefinedOr(options.search), (spec) => defineSearch(spec, columns)),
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
    Array.filterMap(order, (entry) => {
        const descending = !Predicate.isString(entry);
        const column = Record.get(columns, descending ? entry.descending : entry);
        return Option.isSome(column) ? Result.succeed({ name: column.value.name, descending }) : Result.failVoid;
    });
const keyWhere = (keyNames: readonly string[], keyValues: readonly Readonly<Record<string, unknown>>[]) => Record.fromIterableWith(keyNames, (column) => [column, JSON.stringify(Array.dedupe(keyValues.map(Struct.get(column))))]);
const updatableColumns = (writtenEntries: readonly WiredColumn[], keyFieldSet: ReadonlySet<string>, kept: readonly string[]) => writtenEntries.filter(({ field }) => !(keyFieldSet.has(field) || kept.includes(field))).map(Struct.get('entry'));
const withFragments = <I, A, E, R>(fragments: TableFragments, run: (parts: ResolvedFragments, input: I) => Effect.Effect<A, E, R>) =>
    Effect.fnUntraced(function* (input: I) {
        return yield* run(yield* fragments, input);
    });
const buildSelect = (columns: Table['columns'], parts: ResolvedFragments, { where, order, limit, offset, per }: EncodedSelect) => parts.select({ where, order: resolveOrder(columns, order), limit, offset, per: Option.flatMap(per, (field) => Option.map(Record.get(columns, field), Struct.get('name'))) });
const compileSchemas = <F extends Fields>(table: Table<F, TableCapabilities>) => {
    const keyNames = new Set(table.key);
    const keyFields: readonly string[] = Record.keys(Record.filter(table.columns, ({ name }) => keyNames.has(name)));
    const keyFieldSet = new Set(keyFields);
    const pickKey = Struct.pick<Readonly<Record<string, unknown>>, readonly string[]>(keyFields);
    const wired: readonly WiredColumn[] = Record.toEntries(table.columns).map(([field, entry]: readonly [string, Column]) => ({ field, entry, wire: encodeWire(entry) }));
    const writtenEntries = wired.filter(({ entry }) => Option.isNone(entry.generated));
    const keyEntries = wired.filter(({ field }) => keyFieldSet.has(field));
    const keyColumnNames = keyEntries.map(({ entry }) => entry.name);
    const writtenKeyMap = Record.fromIterableWith(writtenEntries, ({ field, entry }) => [field, entry.name]);
    const fieldName = Schema.Literals(Record.keys(table.columns));
    const Batch = Schema.Array(Schema.Struct(Record.fromIterableWith(writtenEntries, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(writtenKeyMap)));
    const DistinctBatch = Batch.check(Schema.makeFilter((rows) => HashSet.size(HashSet.fromIterable(rows.map(pickKey))) === rows.length, { expected: 'rows with distinct keys' }));
    const Key = Schema.Struct(Record.fromIterableWith(keyEntries, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(Record.fromIterableWith(keyEntries, ({ field, entry }) => [field, entry.name])));
    const PatchSchema = Schema.Struct(Record.fromIterableWith(writtenEntries, ({ field, wire }) => [field, Schema.optionalKey(wire)]))
        .check(Schema.makeFilter((patch) => Object.values(patch).some(Predicate.isNotUndefined), { expected: 'at least one field to update' }))
        .pipe(Schema.encodeKeys(writtenKeyMap));
    const SelectionSchema = Schema.Struct(Record.fromIterableWith(wired, ({ field, wire }) => [field, fieldSelectionSchema(wire)])).pipe(Schema.encodeKeys(Record.fromIterableWith(wired, ({ field, entry }) => [field, entry.name])));
    const SelectRequest = Schema.Struct({ where: SelectionSchema, order: Schema.Array(Schema.Union([fieldName, Schema.Struct({ descending: fieldName })])), limit: Schema.Option(Schema.Natural), offset: Schema.Option(Schema.Natural), per: Schema.Option(fieldName) });
    const UpdateRequest = Schema.Struct({ where: SelectionSchema, patch: PatchSchema });
    const UpsertRequest = Schema.Struct({ rows: Schema.fromJsonString(DistinctBatch), kept: Schema.Array(Schema.String) });
    const UpsertResult = Schema.Struct({ key: Schema.Struct(Record.filter(table.schema.fields, (_, field) => keyFieldSet.has(field))), inserted: Schema.BooleanFromBit });
    return { keyFieldSet, keyColumnNames, pickKey, writtenEntries, Batch, Key, SelectionSchema, SelectRequest, UpdateRequest, UpsertRequest, UpsertResult };
};
const compileDocumentCodecs = (table: Table<Fields, TableCapabilities>): Option.Option<DocumentCodecs> => {
    const codecs = Record.filterMap(origins.get(table)?.documents ?? {}, (forms, field) => {
        const entry = Record.get(table.columns, field);
        return forms === undefined || Option.isNone(entry) ? Result.failVoid : Result.succeed(Function.flow(Schema.decodeUnknownEffect(Schema.Union([entry.value.schema, ...forms])), Effect.flatMap(Schema.encodeUnknownEffect(entry.value.schema))));
    });
    return Record.isEmptyRecord(codecs) ? Option.none() : Option.some(codecs);
};
const upgradeRow = Effect.fnUntraced(function* <F extends Fields>(
    tableName: string,
    documents: DocumentCodecs,
    decode: (row: unknown) => Effect.Effect<Schema.Struct.Type<F>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']>,
    pickKey: (row: Readonly<Record<string, unknown>>) => Readonly<Record<string, unknown>>,
    row: SqlConnection.Row,
): Effect.fn.Return<Result.Result<UpgradedRow<F>, void>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']> {
    const direct = yield* Effect.result(decode(row));
    if (Result.isSuccess(direct)) {
        return Result.succeed({ raw: row, row: direct.success, earlier: false });
    }
    const upgraded = yield* Effect.result(Effect.all(Record.map(documents, (upgrade, field) => upgrade(row[field]))));
    if (Result.isFailure(upgraded)) {
        yield* Effect.annotateLogs(Effect.logInfo('row skipped: document matches no declared schema', upgraded.failure), { table: tableName, ...pickKey(row) });
        return Result.failVoid;
    }
    const merged = { ...row, ...upgraded.success };
    return Result.succeed({ raw: merged, row: yield* decode(merged), earlier: true });
});
const makeUpgrader =
    <F extends Fields>(tableName: string, documents: DocumentCodecs, decode: (row: unknown) => Effect.Effect<Schema.Struct.Type<F>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']>, pickKey: (row: Readonly<Record<string, unknown>>) => Readonly<Record<string, unknown>>): RowUpgrader<F> =>
    (row) =>
        upgradeRow(tableName, documents, decode, pickKey, row);
const upgradeAndPersist = Effect.fnUntraced(function* <F extends Fields, E, R>(raw: readonly SqlConnection.Row[], upgrade: RowUpgrader<F>, persist: (rows: Array.NonEmptyReadonlyArray<Schema.Struct.Type<F>>) => Effect.Effect<unknown, E, R>) {
    const held = yield* Effect.filterMapEffect(raw, upgrade);
    const stale = held.filter(Struct.get('earlier')).map(Struct.get('row'));
    if (Array.isReadonlyArrayNonEmpty(stale)) {
        yield* persist(stale);
    }
    return held.map(Struct.get('row'));
});
const compileSearch = <F extends Fields>(table: Table<F, TableCapabilities>, fragments: TableFragments, searchable: Option.Option.Value<Table['search']>) =>
    SqlSchema.findAll({
        Request: Search,
        Result: Schema.Struct({ row: table.schema, rank: Schema.Finite, highlight: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.fromJsonString, Schema.OptionFromNullOr) }),
        execute: withFragments(fragments, (parts, { text, count, marks }) => parts.search(searchable, text, marks, count)),
    });
const batchGet = Effect.fnUntraced(function* <F extends Fields>(
    fragments: TableFragments,
    keyColumnNames: readonly string[],
    upgrader: Option.Option<RowUpgrader<F>>,
    requests: Array.NonEmptyReadonlyArray<Readonly<Record<string, unknown>>>,
): Effect.fn.Return<readonly SqlConnection.Row[], SqlError.SqlError | Schema.SchemaError, Engine | SqlClient.SqlClient | Schema.Struct<F>['DecodingServices']> {
    const parts = yield* fragments;
    const raw = yield* parts.select({ where: keyWhere(keyColumnNames, requests), order: [], limit: Option.none(), offset: Option.none(), per: Option.none() });
    return Option.isSome(upgrader) ? yield* Effect.filterMapEffect(raw, Function.flow(upgrader.value, Effect.map(Result.map(Struct.get('raw'))))) : raw;
});
const openRowStream = Effect.fnUntraced(function* <F extends Fields, Req>(
    columns: Table['columns'],
    fragments: TableFragments,
    encodeSelect: (request: Req) => Effect.Effect<EncodedSelect, Schema.SchemaError>,
    decode: (row: unknown) => Effect.Effect<Schema.Struct.Type<F>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']>,
    upgrader: Option.Option<RowUpgrader<F>>,
    request: Req,
) {
    const encoded = yield* encodeSelect(request);
    const parts = yield* fragments;
    const statement = buildSelect(columns, parts, encoded);
    const source = parts.streaming ? statement.stream : Stream.fromIterableEffect(statement);
    return Option.isSome(upgrader) ? Stream.filterMapEffect(source, Function.flow(upgrader.value, Effect.map(Result.map(Struct.get('row'))))) : Stream.mapEffect(source, decode);
});
const compileQueries = <F extends Fields>(table: Table<F, TableCapabilities>) => {
    const fragments = Engine.fragments(table);
    const { keyFieldSet, keyColumnNames, pickKey, writtenEntries, Batch, Key, SelectionSchema, SelectRequest, UpdateRequest, UpsertRequest, UpsertResult } = compileSchemas(table);
    const decode = Schema.decodeUnknownEffect(table.schema);
    const encodeSelect = Schema.encodeEffect(SelectRequest);
    const upgrader = Option.map(compileDocumentCodecs(table), (documents) => makeUpgrader(table.name, documents, decode, pickKey));
    const upsert = SqlSchema.findAll({
        Request: UpsertRequest,
        Result: UpsertResult,
        execute: withFragments(fragments, (parts, { rows, kept }) => parts.upsert(rows, updatableColumns(writtenEntries, keyFieldSet, kept))),
    });
    const executeSelect = withFragments(fragments, (parts, request: typeof SelectRequest.Encoded) => buildSelect(table.columns, parts, request));
    const executeGet = withFragments(fragments, (parts, key: typeof Key.Encoded) => parts.select({ where: keyWhere(keyColumnNames, [key]), order: [], limit: Option.some(1), offset: Option.none(), per: Option.none() }));
    const executeUpdate = withFragments(fragments, (parts, { where, patch }: typeof UpdateRequest.Encoded) => parts.update(where, patch));
    const executeDelete = withFragments(fragments, (parts, where: typeof SelectionSchema.Encoded) => parts.remove(where));
    const common = {
        pickKey,
        insert: SqlSchema.findNonEmpty({ Request: Batch, Result: table.schema, execute: withFragments(fragments, (parts, encoded) => parts.insert(JSON.stringify(encoded), encoded)) }),
        ensure: SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: table.schema, execute: withFragments(fragments, (parts, body) => parts.ensure(body)) }),
        upsert,
        count: Function.flow(SqlSchema.findOne({ Request: SelectionSchema, Result: CountRow, execute: withFragments(fragments, (parts, where) => parts.count(where)) }), Effect.catchTag('NoSuchElementError', Effect.die), Effect.map(Struct.get('count'))),
        exists: Function.flow(SqlSchema.findOneOption({ Request: SelectionSchema, Result: ExistsRow, execute: withFragments(fragments, (parts, where) => parts.exists(where)) }), Effect.map(Option.isSome)),
        stream: (request: typeof SelectRequest.Type) => Stream.unwrap(openRowStream(table.columns, fragments, encodeSelect, decode, upgrader, request)),
        resolver: SqlResolver.findById({ Id: Key, Result: table.schema, ResultId: pickKey, execute: (requests) => batchGet(fragments, keyColumnNames, upgrader, requests) }),
        search: Option.map(table.search, (searchable) => compileSearch(table, fragments, searchable)),
    };
    if (Option.isNone(upgrader)) {
        return {
            ...common,
            get: SqlSchema.findOneOption({ Request: Key, Result: table.schema, execute: executeGet }),
            select: SqlSchema.findAll({ Request: SelectRequest, Result: table.schema, execute: executeSelect }),
            update: SqlSchema.findAll({ Request: UpdateRequest, Result: table.schema, execute: executeUpdate }),
            remove: SqlSchema.findAll({ Request: SelectionSchema, Result: table.schema, execute: executeDelete }),
        };
    }
    const upgrade = upgrader.value;
    const persist = (rows: Array.NonEmptyReadonlyArray<Schema.Struct.Type<F>>) => upsert({ rows, kept: [] });
    const persistUpgraded = (raw: readonly SqlConnection.Row[]) => upgradeAndPersist(raw, upgrade, persist);
    const upgradeRows = (raw: readonly SqlConnection.Row[]) => Effect.map(Effect.filterMapEffect(raw, upgrade), Array.map(Struct.get('row')));
    const getRaw = SqlSchema.findAll({ Request: Key, Result: Row, execute: executeGet });
    const selectRaw = SqlSchema.findAll({ Request: SelectRequest, Result: Row, execute: executeSelect });
    const updateRaw = SqlSchema.findAll({ Request: UpdateRequest, Result: Row, execute: executeUpdate });
    const deleteRaw = SqlSchema.findAll({ Request: SelectionSchema, Result: Row, execute: executeDelete });
    return {
        ...common,
        get: Function.flow(getRaw, Effect.flatMap(persistUpgraded), Effect.map(Array.head)),
        select: Function.flow(selectRaw, Effect.flatMap(persistUpgraded)),
        update: Function.flow(updateRaw, Effect.flatMap(upgradeRows)),
        remove: Function.flow(deleteRaw, Effect.flatMap(upgradeRows)),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Table };
