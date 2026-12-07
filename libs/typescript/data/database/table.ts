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
type Words = {
    readonly configuration: string;
    readonly filters: readonly string[];
    readonly tokenize: string;
};
type Tokenizer = Data.TaggedEnum<{ Trigram: object; Words: Words }>;
type TableOptions<F extends Fields> = {
    readonly key?: Array.NonEmptyReadonlyArray<NonNullKey<F>>;
    readonly defaults?: { readonly [K in keyof F]?: Exclude<F[K]['Encoded'], Uint8Array | ArrayBuffer | readonly number[]> };
    readonly generated?: Readonly<Partial<Record<keyof F & string, { readonly from: keyof F & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<F> }>>>;
    readonly indexes?: readonly {
        readonly columns: Array.NonEmptyReadonlyArray<(keyof F & string) | { readonly casefold: keyof F & string }>;
        readonly unique?: true;
        readonly where?: Where<F>;
        readonly include?: readonly (keyof F & string)[];
        readonly method?: IndexMethod;
    }[];
    readonly references?: readonly { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly table: Table; readonly onDelete?: typeof ReferentialAction.Type }[];
    readonly search?: { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly tokenizer: 'trigram' | Words };
    readonly withoutRowid?: true;
    readonly tenant?: { readonly column: NonNullKey<F>; readonly setting: string };
    readonly mergeTree?: { readonly expires?: { readonly column: NonNullKey<F>; readonly after: Duration.Input }; readonly version?: NonNullKey<F>; readonly codecs?: Readonly<Partial<Record<keyof F & string, Array.NonEmptyReadonlyArray<string>>>> };
    readonly renamed?: Readonly<Partial<Record<keyof F & string, string>>>;
    readonly renamedFrom?: string;
    readonly retype?: readonly (keyof F & string)[];
    readonly documents?: { readonly [K in keyof F & string]?: readonly Schema.Codec<F[K]['Type'], F[K]['Encoded']>[] };
    readonly retired?: readonly string[];
    readonly retiredIndexes?: readonly Array.NonEmptyReadonlyArray<string>[];
};
interface TableCapabilities {
    readonly key?: string;
    readonly generated?: string;
    readonly search?: true;
    readonly tenant?: string;
}
type CapabilitiesOf<F extends Fields, O extends TableOptions<F>> = { readonly key: O extends { readonly key: Array.NonEmptyReadonlyArray<infer K extends string> } ? K : 'id' & keyof F } & (O extends { readonly generated: infer G }
    ? [keyof G & string] extends [never]
        ? object
        : { readonly generated: keyof G & string }
    : object) &
    (O extends { readonly search: NonNullable<TableOptions<F>['search']> } ? { readonly search: true } : object) &
    (O extends { readonly tenant: { readonly column: infer C extends NonNullKey<F> } } ? { readonly tenant: C } : object);
type GeneratedOf<C extends TableCapabilities> = C extends { readonly generated: infer G extends string } ? G : never;
type KeyRecord<F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }> = Schema.Struct.Type<Pick<F, C['key']>>;
type InsertRow<F extends Fields, C extends TableCapabilities> = Schema.Struct.Type<Omit<F, GeneratedOf<C>>>;
type Selection<F extends Fields> = {
    readonly [K in keyof F & string]?:
        | Array.NonEmptyReadonlyArray<F[K]['Type']>
        | { readonly not: Array.NonEmptyReadonlyArray<F[K]['Type']> }
        | { readonly gt?: Exclude<F[K]['Type'], null>; readonly gte?: Exclude<F[K]['Type'], null>; readonly lt?: Exclude<F[K]['Type'], null>; readonly lte?: Exclude<F[K]['Type'], null>; readonly between?: readonly [Exclude<F[K]['Type'], null>, Exclude<F[K]['Type'], null>] };
};
type SelectParams<F extends Fields> = { readonly order?: readonly ((keyof F & string) | { readonly descending: keyof F & string })[] } & ({ readonly limit?: number; readonly offset?: number; readonly per?: never } | { readonly limit: number; readonly offset?: number; readonly per: keyof F & string });

// --- [MODELS] --------------------------------------------------------------------------

const ReferentialAction = Schema.Literals(['NO ACTION', 'RESTRICT', 'CASCADE', 'SET NULL', 'SET DEFAULT']);
const ScalarWire = Schema.Union([Schema.String, Schema.Finite]);
const WireValue = Schema.NullOr(ScalarWire);
const CountRow = Schema.Struct({ count: Schema.Union([Schema.Int, Schema.FiniteFromString]) });
class Search extends Schema.Opaque<Search>()(Schema.Struct({ text: Schema.String, count: Schema.Natural, marks: Schema.optional(Schema.Struct({ open: Schema.String, close: Schema.String })) })) {}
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
        table.#spec = { name, options: declared, rename: Function.identity };
        return table;
    };
    static readonly insert = Effect.fn('Table.insert')(<F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<InsertRow<F, C>>) => writeRows(table.name, table.#compiled.insert(rows)));
    static readonly upsert = Effect.fn('Table.upsert')(function* <F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<InsertRow<F, C>>, ...kept: readonly Exclude<keyof F & string, GeneratedOf<C>>[]) {
        const { upsert, pickKey } = table.#compiled;
        const written = yield* upsert({ rows, kept });
        const offeredByKey = HashMap.fromIterable(rows.map((row) => [pickKey(row), row] as const));
        const result = yield* Option.all(written.map(({ key, inserted }) => HashMap.get(offeredByKey, key).pipe(Option.map((row) => ({ row, inserted }))))).pipe(Effect.fromOption, Effect.orDie);
        yield* invalidateNonEmpty(table.name)(result);
        return result;
    });
    static readonly ensure = Effect.fn('Table.ensure')(<F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<InsertRow<F, C>>) => writeRows(table.name, table.#compiled.ensure(rows)));
    static readonly update = Effect.fn('Table.update')(<F extends Fields, C extends TableCapabilities = object>(table: Table<F, C>, where: Selection<F>, patch: Partial<InsertRow<F, C>>) => table.#compiled.update({ where, patch }).pipe(Effect.tap(invalidateNonEmpty(table.name))));
    static readonly get = Effect.fn('Table.get')(<F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }>(table: Table<F, C>, key: KeyRecord<F, C>) => table.#compiled.get(key));
    static readonly select = Effect.fn('Table.select')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => table.#compiled.select({ where, ...options }));
    static readonly count = Effect.fn('Table.count')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}) => table.#compiled.count(where));
    static readonly exists = Effect.fn('Table.exists')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}) => table.#compiled.exists(where));
    static readonly remove = Effect.fn('Table.remove')(<F extends Fields>(table: Table<F>, where: Selection<F>) => table.#compiled.remove(where).pipe(Effect.tap(invalidateNonEmpty(table.name))));
    static readonly stream = <F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => table.#compiled.stream({ where, ...options });
    static readonly watch = <F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => Stream.unwrap(SqlClient.SqlClient.useSync((sql) => sql.reactive([table.name], Table.select(table, where, options))));
    static readonly search = Effect.fn('Table.search')(<F extends Fields, C extends TableCapabilities & { readonly search: true }>(table: Table<F, C>, text: string, limit: number, marks?: NonNullable<Search['marks']>) =>
        table.#compiled.search.pipe(
            Effect.fromOption,
            Effect.orDie,
            Effect.flatMap((find) => find({ text, count: limit, marks })),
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
    #spec: { readonly name: string; readonly options: TableOptions<Shape>; readonly rename: (name: string) => string } | undefined;
    #queries: ReturnType<typeof compileQueries<Shape>> | undefined;
    readonly #renames = new WeakMap<(name: string) => string, Table<Shape, Capabilities>>();
    declare readonly '~capabilities': Capabilities;
    get #compiled() {
        return (this.#queries ??= compileQueries(this, this.#spec?.options.documents ?? {}));
    }
    get jsonPaths() {
        return Array.filterMap(
            Record.values(this.columns),
            Filter.fromPredicateOption(({ generated }) => Option.filter(generated, Column.Generated.$is('Path')).pipe(Option.map(Struct.get('jsonPath')))),
        );
    }
    rename(transform: (name: string) => string): Table<Shape, Capabilities> {
        if (transform === Function.identity) {
            return this;
        }
        return this.#renames.getOrInsertComputed(transform, (next) => {
            const spec = this.#spec ?? { name: this.name, options: {}, rename: Function.identity };
            const compose = spec.rename === Function.identity ? next : Function.flow(spec.rename, next);
            const renamed = new Table<Shape, Capabilities>({ schema: this.schema, name: compose(spec.name), ...define(this.schema.fields, spec.options, compose) });
            renamed.#spec = { ...spec, rename: compose };
            return renamed;
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFINITIONS]

const parseConditions = (where: Where<Fields>, rename: (name: string) => string): ReturnType<typeof Column.Generated.Where>['where'] =>
    Record.collect(Record.filter(where, Predicate.isNotUndefined), (field, rule) => (rule !== null && 'not' in rule ? { column: rename(field), negated: true, values: Option.fromNullOr(rule.not) } : { column: rename(field), negated: false, values: Option.fromNullOr(rule) }));
const define = <F extends Fields>(fields: F, options: TableOptions<F>, rename: (name: string) => string) => {
    const key = Array.map(options.key ?? Array.make('id'), rename);
    const retired = (options.retired ?? []).map(rename);
    const retypes = new Set(options.retype);
    const foreignKeys = (options.references ?? []).map(({ columns: linking, table, onDelete = 'NO ACTION' }): Table['references'][number] => {
        const referenced = table.rename(rename);
        return { columns: Array.map(linking, rename), target: referenced.name, key: referenced.key, onDelete };
    });
    const explicit = (options.indexes ?? []).map(({ columns: indexed, unique, include = [], where = {}, method = 'btree' }): Table['indexes'][number] => {
        const keys = Array.map(indexed, (entry) => (Predicate.isString(entry) ? { column: rename(entry), casefold: false } : { column: rename(entry.casefold), casefold: true }));
        return { keys, unique: unique === true, include: include.map(rename), where: parseConditions(where, rename), method, parts: [...keys.map(Struct.get('column')), ...(method === 'btree' ? [] : [method])] };
    });
    const orders = [key, ...explicit.filter(({ method }) => method === 'btree').map(({ keys }) => Array.takeWhile(keys, ({ casefold }) => !casefold).map(Struct.get('column')))];
    const implicit = foreignKeys
        .filter(({ columns: linked }) => !orders.some((order) => Equal.equals(Array.take(order, linked.length), linked)))
        .map(({ columns: linked }): Table['indexes'][number] => ({ keys: Array.map(linked, (column) => ({ column, casefold: false })), unique: false, include: [], where: [], method: 'btree', parts: linked }));
    const toGenerated = (spec: { readonly from: keyof F & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<F> }) =>
        'where' in spec ? Column.Generated.Where({ where: parseConditions(spec.where, rename) }) : Column.Generated.Path({ ...spec, from: rename(spec.from), jsonPath: ['$', ...spec.path.map((part) => JSON.stringify(part))].join('.') });
    const columns = Record.map<keyof F & string, F[keyof F & string], Column>(fields, (schema, field) => {
        const renamed = rename(field);
        const rawGenerated = options.generated?.[field];
        const generated = rawGenerated === undefined ? undefined : toGenerated(rawGenerated);
        return Column.make(renamed, schema, { default: options.defaults?.[field], generated, renamedFrom: UndefinedOr.map(options.renamed?.[field], rename), generation: Array.countBy(retired, Equal.equals(renamed)), retype: retypes.has(field) });
    });
    const byField: Readonly<Record<string, Column>> = columns;
    return {
        renamedFrom: Option.map(Option.fromUndefinedOr(options.renamedFrom), rename),
        key,
        columns,
        indexes: [...explicit, ...implicit],
        references: foreignKeys,
        search: Option.flatMap(Option.fromUndefinedOr(options.search), ({ columns: searched, tokenizer }) => {
            const matched = Array.filterMap(
                searched,
                Filter.fromPredicateOption((field) => Record.get(byField, field)),
            );
            return Array.isReadonlyArrayNonEmpty(matched) ? Option.some({ columns: matched, tokenizer: tokenizer === 'trigram' ? Table.Tokenizer.Trigram() : Table.Tokenizer.Words({ configuration: tokenizer.configuration, filters: tokenizer.filters, tokenize: tokenizer.tokenize }) }) : Option.none();
        }),
        withoutRowid: options.withoutRowid === true,
        tenant: Option.flatMap(Option.fromUndefinedOr(options.tenant), ({ column, setting }) => Option.map(Record.get(byField, column), (found) => ({ column: found, setting }))),
        mergeTree: {
            expires: Option.map(Option.fromUndefinedOr(options.mergeTree?.expires), ({ column, after }) => ({ column: rename(column), after: Duration.fromInputUnsafe(after) })),
            version: Option.map(Option.fromUndefinedOr(options.mergeTree?.version), rename),
            codecs: Record.getSomes(Record.mapEntries(columns, ({ name }, field) => [name, Option.fromUndefinedOr(options.mergeTree?.codecs?.[field])])),
        },
        retired: { columns: retired, indexes: (options.retiredIndexes ?? []).map((parts) => parts.map(rename)) },
    };
};

// --- [QUERIES]

const invalidate = Effect.fnUntraced(function* (name: string) {
    const reactivity = yield* Effect.serviceOption(Reactivity.Reactivity);
    if (Option.isSome(reactivity)) {
        yield* reactivity.value.invalidate([name]);
    }
});
const invalidateNonEmpty = (name: string) => (rows: readonly unknown[]) => (Array.isReadonlyArrayNonEmpty(rows) ? invalidate(name) : Effect.void);
const writeRows = <A, E, R>(name: string, effect: Effect.Effect<A, E | Cause.NoSuchElementError, R>) => effect.pipe(Effect.catchTag('NoSuchElementError', Effect.die), Effect.tap(invalidate(name)));
const compileQueries = <F extends Fields>(table: Table<F, TableCapabilities>, declaredDocuments: Readonly<Record<string, readonly Schema.Decoder<unknown>[] | undefined>>) => {
    const fragments = Engine.fragments(table);
    const columns: Table['columns'] = table.columns;
    const keyNames = new Set(table.key);
    const wired = Record.toEntries(columns).map(([field, entry]) => ({ field, entry, wire: entry.kind === 'blob' ? Schema.encodeTo(Schema.NullOr(Schema.Uint8ArrayFromHex))(entry.schema) : Schema.encodeTo(WireValue)(entry.schema) }));
    const writableEntries = wired.filter(({ entry }) => Option.isNone(entry.generated));
    const keyEntries = wired.filter(({ entry }) => keyNames.has(entry.name));
    const keyFields = keyEntries.map(Struct.get('field'));
    const keyFieldSet = new Set(keyFields);
    const pickKey = Struct.pick<Readonly<Record<string, unknown>>, readonly string[]>(keyFields);
    const writableKeyMap = Record.fromIterableWith(writableEntries, ({ field, entry }) => [field, entry.name]);
    const fieldName = Schema.Literals(Record.keys(columns));
    const Batch = Schema.Array(Schema.Struct(Record.fromIterableWith(writableEntries, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(writableKeyMap)));
    const Key = Schema.Struct(Record.fromIterableWith(keyEntries, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(Record.fromIterableWith(keyEntries, ({ field, entry }) => [field, entry.name])));
    const SelectionSchema = Schema.Struct(
        Record.fromIterableWith(wired, ({ field, wire }) => {
            const list = wire.pipe(Schema.NonEmptyArray, Schema.fromJsonString);
            const bound = Schema.encodeTo(ScalarWire)(wire);
            const range = Schema.Struct({ gt: Schema.optionalKey(bound), gte: Schema.optionalKey(bound), lt: Schema.optionalKey(bound), lte: Schema.optionalKey(bound), between: Schema.optionalKey(Schema.Tuple([bound, bound])) }).check(
                Schema.makeFilter((bounds) => Object.values(bounds).some(Predicate.isNotUndefined), { expected: 'at least one range bound' }),
            );
            return [field, Schema.optionalKey(Schema.Union([list, Schema.Struct({ not: list }), range]))];
        }),
    ).pipe(Schema.encodeKeys(Record.fromIterableWith(wired, ({ field, entry }) => [field, entry.name])));
    const SelectRequest = Schema.Struct({
        where: SelectionSchema,
        order: Schema.Union([fieldName, Schema.Struct({ descending: fieldName })]).pipe(Schema.Array, Schema.optional),
        limit: Schema.optional(Schema.Natural),
        offset: Schema.optional(Schema.Natural),
        per: Schema.optional(fieldName),
    });
    const decodeRow = Schema.decodeUnknownEffect(table.schema);
    const encodeSelect = Schema.encodeEffect(SelectRequest);
    const documentCodecs = Record.filterMap(declaredDocuments, (forms, field) => {
        if (forms === undefined) {
            return Result.failVoid;
        }
        return Option.match(Record.get(columns, field), {
            onNone: () => Result.failVoid,
            onSome: ({ schema }) => Result.succeed(Function.flow(Schema.decodeUnknownEffect(Schema.Union([schema, ...forms])), Effect.flatMap(Schema.encodeUnknownEffect(schema)))),
        });
    });
    const upgrader = Record.isEmptyRecord(documentCodecs)
        ? Option.none()
        : Option.some(
              Effect.fnUntraced(function* (row: SqlConnection.Row): Effect.fn.Return<Result.Result<{ readonly raw: SqlConnection.Row; readonly row: Schema.Struct.Type<F>; readonly upgraded: boolean }, void>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']> {
                  const direct = yield* Effect.result(decodeRow(row));
                  if (Result.isSuccess(direct)) {
                      return Result.succeed({ raw: row, row: direct.success, upgraded: false });
                  }
                  const migrated = yield* Effect.result(Effect.all(Record.map(documentCodecs, (upgrade, field) => upgrade(row[field]))));
                  if (Result.isFailure(migrated)) {
                      yield* Effect.annotateLogs(Effect.logInfo('row skipped: document matches no declared schema', migrated.failure), { table: table.name, ...pickKey(row) });
                      return Result.failVoid;
                  }
                  const merged = { ...row, ...migrated.success };
                  return Result.succeed({ raw: merged, row: yield* decodeRow(merged), upgraded: true });
              }),
          );
    const keyWhere = (values: readonly Readonly<Record<string, unknown>>[]) => Record.fromIterableWith(table.key, (column) => [column, JSON.stringify(Array.dedupe(values.map(Struct.get(column))))]);
    const buildSelect = (parts: Effect.Success<typeof fragments>, { where, order = [], limit, offset, per }: typeof SelectRequest.Encoded) =>
        parts.select({
            where,
            order: Array.filterMap(
                order,
                Filter.fromPredicateOption((entry) => Option.map(Record.get(columns, Predicate.isString(entry) ? entry : entry.descending), ({ name }) => ({ name, descending: !Predicate.isString(entry) }))),
            ),
            limit: Option.fromUndefinedOr(limit),
            offset: Option.fromUndefinedOr(offset),
            per: Option.flatMap(Option.fromUndefinedOr(per), (field) => Option.map(Record.get(columns, field), Struct.get('name'))),
        });
    const upsert = SqlSchema.findAll({
        Request: Schema.Struct({
            rows: Schema.fromJsonString(Batch.check(Schema.makeFilter((rows) => HashSet.size(HashSet.fromIterable(rows.map(pickKey))) === rows.length, { expected: 'rows with distinct keys' }))),
            kept: Schema.Array(Schema.String),
        }),
        Result: Schema.Struct({ key: Schema.Struct(Record.filter(table.schema.fields, (_, field) => keyFieldSet.has(field))), inserted: Schema.BooleanFromBit }),
        execute: ({ rows, kept }) => {
            const updated = Array.filterMap(writableEntries, ({ field, entry }) => (keyFieldSet.has(field) || kept.includes(field) ? Result.failVoid : Result.succeed(entry)));
            return Effect.flatMap(fragments, (parts) => parts.upsert(rows, updated));
        },
    });
    const executeGet = (key: typeof Key.Encoded) => Effect.flatMap(fragments, (parts) => parts.select({ where: keyWhere([key]), order: [], limit: Option.some(1), offset: Option.none(), per: Option.none() }));
    const queryAll = <Req extends Schema.Constraint, E, R>(Request: Req, execute: (request: Req['Encoded']) => Effect.Effect<readonly SqlConnection.Row[], E, R>, persist: boolean) => {
        if (Option.isNone(upgrader)) {
            return SqlSchema.findAll({ Request, Result: table.schema, execute });
        }
        const upgrade = upgrader.value;
        const encodeRequest = Schema.encodeEffect(Request);
        const decodeRows = Effect.fnUntraced(function* (rows: readonly SqlConnection.Row[]) {
            const decoded = yield* Effect.filterMapEffect(rows, upgrade);
            if (persist) {
                const migrated = Array.filterMap(decoded, ({ upgraded, row }) => (upgraded ? Result.succeed(row) : Result.failVoid));
                if (Array.isReadonlyArrayNonEmpty(migrated)) {
                    yield* upsert({ rows: migrated, kept: [] });
                }
            }
            return decoded.map(Struct.get('row'));
        });
        return (request: Req['Type']) => encodeRequest(request).pipe(Effect.flatMap(execute), Effect.flatMap(decodeRows));
    };
    const openStream = Effect.fnUntraced(function* (request: typeof SelectRequest.Type) {
        const encoded = yield* encodeSelect(request);
        const parts = yield* fragments;
        const statement = buildSelect(parts, encoded);
        const source = parts.streaming ? statement.stream : Stream.fromIterableEffect(statement);
        return Option.isSome(upgrader) ? Stream.filterMapEffect(source, Function.flow(upgrader.value, Effect.map(Result.map(Struct.get('row'))))) : Stream.mapEffect(source, (row) => decodeRow(row));
    });
    const batchGet = Effect.fnUntraced(function* (requests: Array.NonEmptyReadonlyArray<Readonly<Record<string, unknown>>>): Effect.fn.Return<readonly SqlConnection.Row[], SqlError.SqlError | Schema.SchemaError, Engine | SqlClient.SqlClient | Schema.Struct<F>['DecodingServices']> {
        const parts = yield* fragments;
        const raw = yield* parts.select({ where: keyWhere(requests), order: [], limit: Option.none(), offset: Option.none(), per: Option.none() });
        return Option.isSome(upgrader) ? yield* Effect.filterMapEffect(raw, Function.flow(upgrader.value, Effect.map(Result.map(Struct.get('raw'))))) : raw;
    });
    return {
        pickKey,
        insert: SqlSchema.findNonEmpty({ Request: Batch, Result: table.schema, execute: (encoded) => Effect.flatMap(fragments, (parts) => parts.insert(JSON.stringify(encoded), encoded)) }),
        ensure: SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: table.schema, execute: (body) => Effect.flatMap(fragments, (parts) => parts.ensure(body)) }),
        upsert,
        get: Option.isNone(upgrader) ? SqlSchema.findOneOption({ Request: Key, Result: table.schema, execute: executeGet }) : Function.flow(queryAll(Key, executeGet, true), Effect.map(Array.head)),
        select: queryAll(SelectRequest, (request) => Effect.flatMap(fragments, (parts) => buildSelect(parts, request)), true),
        update: queryAll(
            Schema.Struct({
                where: SelectionSchema,
                patch: Schema.Struct(Record.fromIterableWith(writableEntries, ({ field, wire }) => [field, Schema.optionalKey(wire)]))
                    .check(Schema.makeFilter((patch) => Object.values(patch).some(Predicate.isNotUndefined), { expected: 'at least one field to update' }))
                    .pipe(Schema.encodeKeys(writableKeyMap)),
            }),
            ({ where, patch }) => Effect.flatMap(fragments, (parts) => parts.update(where, patch)),
            false,
        ),
        remove: queryAll(SelectionSchema, (where) => Effect.flatMap(fragments, (parts) => parts.remove(where)), false),
        count: Function.flow(SqlSchema.findOne({ Request: SelectionSchema, Result: CountRow, execute: (where) => Effect.flatMap(fragments, (parts) => parts.count(where)) }), Effect.catchTag('NoSuchElementError', Effect.die), Effect.map(Struct.get('count'))),
        exists: Function.flow(SqlSchema.findOneOption({ Request: SelectionSchema, Result: Schema.Unknown, execute: (where) => Effect.flatMap(fragments, (parts) => parts.exists(where)) }), Effect.map(Option.isSome)),
        stream: Function.flow(openStream, Stream.unwrap),
        resolver: SqlResolver.findById({ Id: Key, Result: table.schema, ResultId: pickKey, execute: batchGet }),
        search: Option.map(table.search, (searchable) =>
            SqlSchema.findAll({
                Request: Search,
                Result: Schema.Struct({ row: table.schema, rank: Schema.Finite, highlight: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.fromJsonString, Schema.OptionFromNullOr) }),
                execute: ({ text, count, marks }) => Effect.flatMap(fragments, (parts) => parts.search(searchable, text, Option.fromUndefinedOr(marks), count)),
            }),
        ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Table };
