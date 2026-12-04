import { Array, Data, Duration, Effect, Equal, Filter, Function, HashMap, HashSet, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { SqlClient, SqlSchema, type Statement } from 'effect/sql';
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
    readonly generated?: string;
    readonly search?: true;
    readonly tenant?: string;
}
type CapabilitiesOf<F extends Fields, O extends TableOptions<F>> = (O extends { readonly generated: infer G } ? ([keyof G & string] extends [never] ? object : { readonly generated: keyof G & string }) : object) &
    (O extends { readonly search: NonNullable<TableOptions<F>['search']> } ? { readonly search: true } : object) &
    (O extends { readonly tenant: { readonly column: infer C extends Present<F> } } ? { readonly tenant: C } : object);
type GeneratedOf<C extends TableCapabilities> = C extends { readonly generated: infer G extends string } ? G : never;
type Written<F extends Fields, C extends TableCapabilities> = Schema.Struct.Type<Omit<F, GeneratedOf<C>>>;
type Selection<F extends Fields> = { readonly [K in keyof F & string]?: Array.NonEmptyReadonlyArray<F[K]['Type']> | { readonly not: Array.NonEmptyReadonlyArray<F[K]['Type']> } };
interface TableOrigin {
    readonly name: string;
    readonly options: Omit<TableOptions<Fields>, 'documents'>;
    readonly documents: Readonly<Record<string, readonly Schema.Codec<unknown, unknown>[] | undefined>>;
    readonly rename: (name: string) => string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const origins = new WeakMap<object, TableOrigin>();

// --- [MODELS] --------------------------------------------------------------------------

const IndexMethod = Schema.Literals(['btree', 'gin', 'gist', 'brin']);
const ReferentialAction = Schema.Literals(['NO ACTION', 'RESTRICT', 'CASCADE', 'SET NULL', 'SET DEFAULT']);
const Row = Schema.Record(Schema.String, Schema.Unknown);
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
    static readonly insert = <F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<Written<F, C>>) => Effect.catchTag(table.#queries(table).insert(rows), 'NoSuchElementError', Effect.die);
    static readonly upsert = Effect.fnUntraced(function* <F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<Written<F, C>>, ...kept: readonly Exclude<keyof F & string, GeneratedOf<C>>[]) {
        const { upsert, pickKey } = table.#queries(table);
        const offered = HashMap.fromIterable(rows.map((row) => [pickKey(row), row] as const));
        const written = yield* upsert({ rows, kept });
        return yield* Option.all(written.map(({ key, inserted }) => Option.all({ row: HashMap.get(offered, key), inserted: Option.some(inserted) }))).pipe(Effect.fromOption, Effect.orDie);
    });
    static readonly ensure = <F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<Written<F, C>>) => Effect.catchTag(table.#queries(table).ensure(rows), 'NoSuchElementError', Effect.die);
    static readonly select = <F extends Fields>(
        table: Table<F>,
        where: Selection<F>,
        { order = [], limit, per }: { readonly order?: readonly ((keyof F & string) | { readonly descending: keyof F & string })[] } & ({ readonly limit?: number; readonly per?: never } | { readonly limit: number; readonly per: keyof F & string }) = {},
    ) => table.#queries(table).select({ where, order, limit: Option.fromUndefinedOr(limit), per: Option.fromUndefinedOr(per) });
    static readonly remove = <F extends Fields>(table: Table<F>, where: Selection<F>) => table.#queries(table).remove(where);
    static readonly search = <F extends Fields, C extends TableCapabilities & { readonly search: true }>(table: Table<F, C>, text: string, limit: number, marks?: Option.Option.Value<(typeof Search.Type)['marks']>) =>
        table.#queries(table).search.pipe(
            Effect.fromOption,
            Effect.orDie,
            Effect.flatMap((find) => find({ text, count: limit, marks: Option.fromUndefinedOr(marks) })),
        );
    static readonly withTenant = Effect.fnUntraced(function* <F extends Fields, C extends TableCapabilities & { readonly tenant: keyof F & string }, A, E, R>(table: Table<F, C>, id: F[C['tenant']]['Type'], effect: Effect.Effect<A, E, R>) {
        const { column, setting } = yield* table.tenant.pipe(Effect.fromOption, Effect.orDie);
        const [sql, engine, encoded] = yield* Effect.all([SqlClient.SqlClient, Engine, Schema.encodeEffect(column.schema)(id)]);
        const scoped = yield* Effect.orDie(Effect.fromNullishOr(engine.rows?.tenant));
        return yield* sql.withTransaction(Effect.andThen(scoped(sql, setting, encoded), effect));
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
    rename(transform: (name: string) => string) {
        return this.#renamed(transform);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFINITIONS]

const parseConditions = (where: Where<Fields>, rename: (name: string) => string): ReturnType<typeof Column.Generated.Where>['where'] =>
    Record.collect(Record.filter(where, Predicate.isNotUndefined), (field, rule) => (rule !== null && 'not' in rule ? { column: rename(field), negated: true, values: Option.fromNullOr(rule.not) } : { column: rename(field), negated: false, values: Option.fromNullOr(rule) }));
const define = <F extends Fields>(fields: F, options: Omit<TableOptions<F>, 'documents'>, rename: (name: string) => string) => {
    const key = Array.map(options.key ?? Array.make('id'), rename);
    const retired = (options.retired ?? []).map(rename);
    const declaredIndexes = (options.indexes ?? []).map(({ columns, unique = false, include = [], where = {}, method = 'btree' }) => ({
        keys: Array.map(columns, (entry) => (Predicate.isString(entry) ? { column: rename(entry), casefold: false } : { column: rename(entry.casefold), casefold: true })),
        unique,
        include: include.map(rename),
        where: parseConditions(where, rename),
        method,
    }));
    const foreignKeys = (options.references ?? []).map(({ columns: linking, table, onDelete = 'NO ACTION' }) => ({ columns: Array.map(linking, rename), target: rename(table.name), key: Array.map(table.key, rename), onDelete }));
    const orders = [key, ...declaredIndexes.filter(({ method }) => method === 'btree').map((index) => Array.takeWhile(index.keys, ({ casefold }) => !casefold).map(({ column }) => column))];
    const implicitIndexes: readonly (typeof declaredIndexes)[number][] = foreignKeys
        .filter((reference) => !orders.some((order) => Equal.equals(Array.take(order, reference.columns.length), reference.columns)))
        .map((reference) => ({ keys: Array.map(reference.columns, (column) => ({ column, casefold: false })), unique: false, include: [], where: [], method: 'btree' }));
    const declaredGenerated: Readonly<Record<string, NonNullable<TableOptions<Fields>['generated']>[string]>> = options.generated ?? {};
    const generatedColumns = Record.filterMap(declaredGenerated, (spec) =>
        spec === undefined ? Result.failVoid : Result.succeed('where' in spec ? Column.Generated.Where({ where: parseConditions(spec.where, rename) }) : Column.Generated.Path({ from: rename(spec.from), path: spec.path, jsonPath: ['$', ...spec.path.map((part) => JSON.stringify(part))].join('.') })),
    );
    const columns = Record.map<keyof F & string, F[keyof F & string], Column>(fields, (schema, field) => {
        const renamed = rename(field);
        return Column.make(renamed, schema, { default: options.defaults?.[field], generated: generatedColumns[field], renamedFrom: UndefinedOr.map(options.renamed?.[field], rename), generation: Array.countBy(retired, Equal.equals(renamed)), retype: options.retype?.includes(field) });
    });
    return {
        renamedFrom: Option.map(Option.fromUndefinedOr(options.renamedFrom), rename),
        key,
        columns,
        indexes: [...declaredIndexes, ...implicitIndexes].map((index) => ({
            ...index,
            parts: [...index.keys.map(({ column }) => column), ...(index.method === 'btree' ? [] : [index.method])],
        })),
        references: foreignKeys,
        search: Option.map(Option.fromUndefinedOr(options.search), ({ columns: searched, tokenizer }) => ({ columns: Array.map(searched, (field): Column => columns[field]), tokenizer: tokenizer === 'trigram' ? Table.Tokenizer.Trigram() : Table.Tokenizer.Words(tokenizer) })),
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
const compileQueries = <F extends Fields>(table: Table<F, TableCapabilities>) => {
    const fragments = Engine.fragments(table);
    const keyNames = new Set(table.key);
    const keyFields: readonly string[] = Record.keys(Record.filter(table.columns, ({ name }) => keyNames.has(name)));
    const keyFieldSet = new Set(keyFields);
    const pickKey = (row: Readonly<Record<string, unknown>>) => Record.fromIterableWith(keyFields, (field) => [field, row[field]]);
    const wired = Record.toEntries(table.columns).map(([field, entry]: readonly [string, Column]) => ({ field, entry, wire: encodeWire(entry) }));
    const writtenEntries = wired.filter(({ entry }) => Option.isNone(entry.generated));
    const Batch = Schema.Array(Schema.Struct(Record.fromIterableWith(writtenEntries, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(Record.fromIterableWith(writtenEntries, ({ field, entry }) => [field, entry.name]))));
    const Selection = Schema.Struct(
        Record.fromIterableWith(wired, ({ field, wire }) => {
            const list = Schema.fromJsonString(Schema.NonEmptyArray(wire));
            return [field, Schema.optionalKey(Schema.Union([list, Schema.Struct({ not: list })]))];
        }),
    ).pipe(Schema.encodeKeys(Record.fromIterableWith(wired, ({ field, entry }) => [field, entry.name])));
    const SelectRequest = Schema.Struct({ where: Selection, order: Schema.Array(Schema.Union([Schema.String, Schema.Struct({ descending: Schema.String })])), limit: Schema.Option(Schema.Natural), per: Schema.Option(Schema.String) });
    const documents = Record.filterMap(origins.get(table)?.documents ?? {}, (forms, field) => {
        const entry = Record.get(table.columns, field);
        return forms === undefined || Option.isNone(entry) ? Result.failVoid : Result.succeed(Function.flow(Schema.decodeUnknownEffect(Schema.Union([entry.value.schema, ...forms])), Effect.flatMap(Schema.encodeUnknownEffect(entry.value.schema))));
    });
    const upsert = SqlSchema.findAll({
        Request: Schema.Struct({ rows: Schema.fromJsonString(Batch.check(Schema.makeFilter((rows) => HashSet.size(HashSet.fromIterable(rows.map(Struct.pick(keyFields)))) === rows.length, { expected: 'rows with distinct keys' }))), kept: Schema.Array(Schema.String) }),
        Result: Schema.Struct({ key: Schema.Struct(Record.filter(table.schema.fields, (_, field) => keyFieldSet.has(field))), inserted: Schema.BooleanFromBit }),
        execute: ({ rows, kept }) => Effect.flatMap(fragments, (parts) => parts.upsert(rows, writtenEntries.filter(({ field }) => !(keyFieldSet.has(field) || kept.includes(field))).map(Struct.get('entry')))),
    });
    const executeSelect = Effect.fnUntraced(function* ({ where, order, limit, per }: typeof SelectRequest.Encoded) {
        const { sql, owner, prefix, reads, keys, where: matching } = yield* fragments;
        const columns = Array.filterMap(order, (entry) => {
            const descending = !Predicate.isString(entry);
            const column = Record.get(table.columns, descending ? entry.descending : entry);
            return Option.isSome(column) ? Result.succeed({ name: column.value.name, descending }) : Result.failVoid;
        });
        const orderBy = (scope: Statement.Fragment) => sql.csv([...columns.map(({ name, descending }) => (descending ? sql`${scope}${sql(name)} DESC` : sql`${scope}${sql(name)}`)), keys(scope)]);
        const filter = matching(where);
        const base = sql`SELECT ${reads()} FROM ${owner} WHERE ${filter} ORDER BY ${orderBy(prefix)}`;
        const partition = Option.flatMap(per, (field) => Record.get(table.columns, field));
        if (Option.isSome(limit) && Option.isSome(partition)) {
            const outer = sql.literal('t.');
            const position = sql('#position');
            return yield* sql`SELECT ${reads(outer)} FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY ${sql(partition.value.name)} ORDER BY ${orderBy(prefix)}) AS ${position} FROM ${owner} WHERE ${filter}) t WHERE t.${position} <= ${limit.value} ORDER BY ${sql.csv([sql`${outer}${sql(partition.value.name)}`, orderBy(outer)])}`;
        }
        return yield* Option.isSome(limit) ? sql`${base} LIMIT ${limit.value}` : base;
    });
    const executeDelete = (where: typeof Selection.Encoded) => Effect.flatMap(fragments, ({ sql, owner, reads, where: matching }) => sql`DELETE FROM ${owner} WHERE ${matching(where)} RETURNING ${reads()}`);
    const common = {
        pickKey,
        insert: SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: table.schema, execute: (body) => Effect.flatMap(fragments, ({ reads, insert }) => insert(body, reads())) }),
        ensure: SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: table.schema, execute: (body) => Effect.flatMap(fragments, (parts) => parts.ensure(body)) }),
        upsert,
        search: Option.map(table.search, (searchable) =>
            SqlSchema.findAll({
                Request: Search,
                Result: Schema.Struct({ row: table.schema, rank: Schema.Finite, highlight: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.fromJsonString, Schema.OptionFromNullOr) }),
                execute: ({ text, count, marks }) => Effect.flatMap(fragments, (parts) => parts.search(searchable, text, marks, count)),
            }),
        ),
    };
    if (Record.isEmptyRecord(documents)) {
        return { ...common, select: SqlSchema.findAll({ Request: SelectRequest, Result: table.schema, execute: executeSelect }), remove: SqlSchema.findAll({ Request: Selection, Result: table.schema, execute: executeDelete }) };
    }
    const decode = Schema.decodeUnknownEffect(table.schema);
    const selectRaw = SqlSchema.findAll({ Request: SelectRequest, Result: Row, execute: executeSelect });
    const deleteRaw = SqlSchema.findAll({ Request: Selection, Result: Row, execute: executeDelete });
    const readRow = Effect.fnUntraced(function* (row: Readonly<Record<string, unknown>>) {
        const direct = yield* Effect.result(decode(row));
        if (Result.isSuccess(direct)) {
            return Result.succeed({ row: direct.success, earlier: false });
        }
        const upgraded = yield* Effect.result(Effect.all(Record.map(documents, (upgrade, field) => upgrade(row[field]))));
        if (Result.isFailure(upgraded)) {
            yield* Effect.annotateLogs(Effect.logInfo('row skipped: document matches no declared schema', upgraded.failure), { table: table.name, ...pickKey(row) });
            return Result.failVoid;
        }
        return Result.succeed({ row: yield* decode({ ...row, ...upgraded.success }), earlier: true });
    });
    return {
        ...common,
        select: Effect.fnUntraced(
            function* (request: typeof SelectRequest.Type) {
                const held = yield* Effect.flatMap(selectRaw(request), Effect.filterMapEffect(readRow));
                const stale = held.filter(Struct.get('earlier')).map(Struct.get('row'));
                if (Array.isReadonlyArrayNonEmpty(stale)) {
                    yield* upsert({ rows: stale, kept: [] });
                }
                return held.map(Struct.get('row'));
            },
            (effect) => SqlClient.SqlClient.use((sql) => sql.withTransaction(effect)),
        ),
        remove: (where: typeof Selection.Type) => deleteRaw(where).pipe(Effect.flatMap(Effect.filterMapEffect(readRow)), Effect.map(Array.map(Struct.get('row')))),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Table };
