import { Array, Cause, Context, Data, Duration, Effect, Equal, Filter, Formatter, Function, HashMap, HashSet, Option, Predicate, Record, RequestResolver, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, SqlResolver, SqlSchema } from 'effect/sql';
import { Engine } from '#/engine';
import { Column } from '#/schema/column';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Record.ReadonlyRecord<string, Column['schema']>;
type Where<F extends Fields> = { readonly [K in keyof F & string]?: null | Array.NonEmptyReadonlyArray<Extract<F[K]['Encoded'], string | number>> | { readonly not: null | Array.NonEmptyReadonlyArray<Extract<F[K]['Encoded'], string | number>> } };
type NonNullKey<F extends Fields> = (string extends keyof F ? string : { readonly [K in keyof F]: null extends F[K]['Encoded'] ? never : K }[keyof F]) & keyof F & string;
type TableOptions<F extends Fields> = {
    readonly key?: Array.NonEmptyReadonlyArray<NonNullKey<F>>;
    readonly defaults?: { readonly [K in keyof F]?: Exclude<F[K]['Encoded'], Uint8Array | ArrayBuffer | readonly number[]> };
    readonly generated?: Partial<Record.ReadonlyRecord<keyof F & string, { readonly from: keyof F & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<F> }>>;
    readonly indexes?: readonly {
        readonly columns: Array.NonEmptyReadonlyArray<(keyof F & string) | { readonly casefold: keyof F & string }>;
        readonly unique?: true;
        readonly where?: Where<F>;
        readonly include?: readonly (keyof F & string)[];
        readonly method?: Table['indexes'][number]['method'];
    }[];
    readonly references?: readonly { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly table: { readonly rename: (transform: Parameters<Table['rename']>[0]) => Pick<Table, 'name' | 'key'> }; readonly onDelete?: Table['references'][number]['onDelete'] }[];
    readonly search?: { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly tokenizer: Option.Option.Value<Table['search']>['tokenizer'] };
    readonly withoutRowid?: true;
    readonly tenant?: { readonly column: NonNullKey<F>; readonly setting: string };
    readonly mergeTree?: { readonly expires?: { readonly column: NonNullKey<F>; readonly after: Duration.Input }; readonly version?: NonNullKey<F>; readonly codecs?: Partial<Record.ReadonlyRecord<keyof F & string, Array.NonEmptyReadonlyArray<string>>> };
    readonly renamed?: Partial<Record.ReadonlyRecord<keyof F & string, string>>;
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
type CapabilitiesOf<F extends Fields, O extends TableOptions<F>> = { readonly key: O extends { readonly key: Array.NonEmptyReadonlyArray<infer K extends string> } ? K : 'id' & keyof F } & (O extends { readonly generated: infer G } ? { readonly generated: keyof G & string } : object) &
    (O extends { readonly search: object } ? { readonly search: true } : object) &
    (O extends { readonly tenant: { readonly column: infer C extends NonNullKey<F> } } ? { readonly tenant: C } : object);
type KeyRecord<F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }> = Schema.Struct.Type<Pick<F, C['key']>>;
type InsertRow<F extends Fields, C extends TableCapabilities> = Schema.Struct.Type<Omit<F, C extends { readonly generated: infer G extends string } ? G : never>>;
type Selection<F extends Fields> = {
    readonly [K in keyof F & string]?:
        | Array.NonEmptyReadonlyArray<F[K]['Type']>
        | { readonly not: Array.NonEmptyReadonlyArray<F[K]['Type']> }
        | { readonly gt?: Exclude<F[K]['Type'], null>; readonly gte?: Exclude<F[K]['Type'], null>; readonly lt?: Exclude<F[K]['Type'], null>; readonly lte?: Exclude<F[K]['Type'], null>; readonly between?: readonly [Exclude<F[K]['Type'], null>, Exclude<F[K]['Type'], null>] };
};
type SelectParams<F extends Fields> = { readonly order?: readonly ((keyof F & string) | { readonly descending: keyof F & string })[] } & ({ readonly limit?: number; readonly offset?: number; readonly per?: never } | { readonly limit: number; readonly offset?: number; readonly per: keyof F & string });

// --- [CONSTANTS] -----------------------------------------------------------------------

const Methods = {
    btree: { suffix: [], orders: true },
    gin: { suffix: ['gin'], orders: false },
    gist: { suffix: ['gist'], orders: false },
    brin: { suffix: ['brin'], orders: false },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const ReferentialAction = Schema.Literals(['NO ACTION', 'RESTRICT', 'CASCADE', 'SET NULL', 'SET DEFAULT']);
const ScalarWire = Schema.Union([Schema.String, Schema.Finite]);
const WireValue = Schema.NullOr(ScalarWire);
const CountRow = Schema.Struct({ count: Schema.Union([Schema.Int, Schema.FiniteFromString]) });
class Search extends Schema.Opaque<Search>()(Schema.Struct({ text: Schema.String, limit: Schema.Natural, marks: Schema.optional(Schema.Struct({ open: Schema.String, close: Schema.String })) })) {}
class Table<const Shape extends Fields = Fields, out Capabilities extends TableCapabilities = object> extends Data.Class<{
    readonly schema: Schema.Struct<Shape>;
    readonly name: string;
    readonly renamedFrom: Option.Option<string>;
    readonly key: Array.NonEmptyReadonlyArray<string>;
    readonly columns: Record.ReadonlyRecord<string, Column>;
    readonly indexes: readonly {
        readonly keys: Array.NonEmptyReadonlyArray<{ readonly column: string; readonly casefold: boolean }>;
        readonly unique: boolean;
        readonly include: readonly string[];
        readonly where: ReturnType<typeof Column.Generated.Where>['where'];
        readonly method: keyof typeof Methods;
        readonly parts: readonly string[];
    }[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string; readonly key: Array.NonEmptyReadonlyArray<string>; readonly onDelete: typeof ReferentialAction.Type }[];
    readonly search: Option.Option<{ readonly columns: Array.NonEmptyReadonlyArray<Column>; readonly tokenizer: Data.TaggedEnum<{ Trigram: object; Words: { readonly configuration: string; readonly filters: readonly string[]; readonly tokenize: string } }> }>;
    readonly withoutRowid: boolean;
    readonly tenant: Option.Option<{ readonly column: Column; readonly setting: string }>;
    readonly mergeTree: { readonly expires: Option.Option<{ readonly column: string; readonly after: Duration.Duration }>; readonly version: Option.Option<string>; readonly codecs: Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>> };
    readonly retired: { readonly columns: readonly string[]; readonly indexes: readonly (readonly string[])[] };
}> {
    // --- [CONSTRUCTORS]

    static readonly ReferentialAction = ReferentialAction;
    static readonly Tokenizer = Data.taggedEnum<Option.Option.Value<Table['search']>['tokenizer']>();
    static readonly make = <const F extends Fields, const O extends TableOptions<F> = object>(name: string, fields: F, ...[options]: 'id' extends NonNullKey<F> ? readonly [options?: O] : readonly [options: O & { readonly key: Array.NonEmptyReadonlyArray<NonNullKey<F>> }]): Table<F, CapabilitiesOf<F, O>> =>
        new Table<F, CapabilitiesOf<F, O>>(Schema.Struct(fields), { name, options: options ?? {}, rename: Function.identity });

    // --- [OPERATIONS]

    static readonly insert = Effect.fn('Table.insert')(<F extends Fields, C extends TableCapabilities>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<InsertRow<F, C>>) => table.#compiled.insert(rows).pipe(Effect.tap(invalidate(table.name))));
    static readonly upsert = Effect.fn('Table.upsert')(function* <F extends Fields, C extends TableCapabilities>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<InsertRow<F, C>>, ...kept: readonly (keyof InsertRow<F, C> & string)[]) {
        const { upsert, pickKey } = table.#compiled;
        const written = yield* upsert({ rows, kept });
        const offeredByKey = HashMap.fromIterable(rows.map((row) => [pickKey(row), row] as const));
        const result = yield* Option.all(written.map(({ key, inserted }) => HashMap.get(offeredByKey, key).pipe(Option.map((row) => ({ row, inserted }))))).pipe(Effect.fromOption, Effect.orDie);
        yield* invalidate(table.name)(result);
        return result;
    });
    static readonly ensure = Effect.fn('Table.ensure')(<F extends Fields, C extends TableCapabilities>(table: Table<F, C>, rows: Array.NonEmptyReadonlyArray<InsertRow<F, C>>) => table.#compiled.ensure(rows).pipe(Effect.tap(invalidate(table.name))));
    static readonly update = Effect.fn('Table.update')(<F extends Fields, C extends TableCapabilities>(table: Table<F, C>, where: Selection<F>, patch: Partial<InsertRow<F, C>>) => table.#compiled.update({ where, patch }).pipe(Effect.tap(invalidate(table.name))));
    static readonly get = Effect.fn('Table.get')(<F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }>(table: Table<F, C>, key: KeyRecord<F, C>) => SqlResolver.request(key, Table.resolver(table)).pipe(Effect.catchNoSuchElement));
    static readonly select = Effect.fn('Table.select')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => table.#compiled.select({ where, ...options }));
    static readonly count = Effect.fn('Table.count')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}) => table.#compiled.count(where));
    static readonly exists = Effect.fn('Table.exists')(<F extends Fields>(table: Table<F>, where: Selection<F> = {}) => table.#compiled.exists(where));
    static readonly remove = Effect.fn('Table.remove')(<F extends Fields>(table: Table<F>, where: Selection<F>) => table.#compiled.remove(where).pipe(Effect.tap(invalidate(table.name))));
    static readonly stream = <F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => table.#compiled.stream({ where, ...options });
    static readonly watch = <F extends Fields>(table: Table<F>, where: Selection<F> = {}, options: SelectParams<F> = {}) => Stream.unwrap(SqlClient.SqlClient.useSync((sql) => sql.reactive([table.name], Table.select(table, where, options))));
    static readonly search = Effect.fn('Table.search')(<F extends Fields, C extends TableCapabilities & { readonly search: true }>(table: Table<F, C>, request: Search) =>
        table.#compiled.search.pipe(
            Effect.fromOption,
            Effect.orDie,
            Effect.flatMap((find) => find(request)),
        ),
    );
    static readonly resolver = <F extends Fields, C extends TableCapabilities & { readonly key: keyof F & string }>(
        table: Table<F, C>,
    ): RequestResolver.RequestResolver<SqlResolver.SqlRequest<KeyRecord<F, C>, Schema.Struct.Type<F>, SqlError.SqlError | Cause.NoSuchElementError | Schema.SchemaError, Engine | SqlClient.SqlClient | Schema.Struct<F>['DecodingServices']>> => table.#compiled.resolver;
    static readonly withTenant = Effect.fn('Table.withTenant')(function* <F extends Fields, C extends TableCapabilities & { readonly tenant: keyof F & string }, A, E, R>(table: Table<F, C>, id: F[C['tenant']]['Type'], effect: Effect.Effect<A, E, R>) {
        const { column, setting } = yield* table.tenant.pipe(Effect.fromOption, Effect.orDie);
        const encoded = yield* Schema.encodeEffect(column.schema)(id);
        return yield* Engine.Tenant.use((tenant) => tenant(setting, encoded, effect));
    });

    // --- [INSTANCE]

    readonly #spec: ConstructorParameters<typeof Table<Shape, Capabilities>>[1];
    #queries: ReturnType<typeof compileQueries<Shape>> | undefined;
    readonly #renames = new WeakMap<(name: string) => string, Table<Shape, Capabilities>>([[Function.identity, this]]);
    declare readonly '~capabilities': Capabilities;
    constructor(schema: Schema.Struct<Shape>, definition: { readonly name: string; readonly options: TableOptions<Shape>; readonly rename: (name: string) => string }) {
        const { name, options, rename } = definition;
        const tableName = rename(name);
        const key = Array.map(options.key ?? Array.make('id'), rename);
        const retired = (options.retired ?? []).map(rename);
        const retypes = new Set(options.retype);
        const foreignKeys = (options.references ?? []).map(({ columns, table, onDelete = 'NO ACTION' }): Table['references'][number] => {
            const referenced = table.rename(rename);
            return { columns: Array.map(columns, rename), target: referenced.name, key: referenced.key, onDelete };
        });
        const explicit = (options.indexes ?? []).map(({ columns, unique = false, include = [], where = {}, method = 'btree' }): Table['indexes'][number] => {
            const keys = Array.map(columns, (entry) => (Predicate.isString(entry) ? { column: rename(entry), casefold: false } : { column: rename(entry.casefold), casefold: true }));
            return { keys, unique, include: include.map(rename), where: parseConditions(where, rename), method, parts: [...keys.map(Struct.get('column')), ...Methods[method].suffix] };
        });
        const orders = [key, ...explicit.filter(({ method }) => Methods[method].orders).map(({ keys }) => Array.takeWhile(keys, ({ casefold }) => !casefold).map(Struct.get('column')))];
        const implicit = foreignKeys
            .filter(({ columns }) => !orders.some((order) => Equal.equals(Array.take(order, columns.length), columns)))
            .map(({ columns }): Table['indexes'][number] => ({ keys: Array.map(columns, (column) => ({ column, casefold: false })), unique: false, include: [], where: [], method: 'btree', parts: columns }));
        const columns = Record.map<keyof Shape & string, Shape[keyof Shape & string], Column>(schema.fields, (fieldSchema, field) => {
            const identifier = rename(field);
            return Column.make(identifier, fieldSchema, {
                default: options.defaults?.[field],
                generated: UndefinedOr.map(options.generated?.[field], (spec: { readonly from: keyof Shape & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<Shape> }) =>
                    'where' in spec ? Column.Generated.Where({ where: parseConditions(spec.where, rename) }) : Column.Generated.Path({ ...spec, from: rename(spec.from), jsonPath: ['$', ...spec.path.map((segment) => Formatter.formatJson(segment))].join('.') }),
                ),
                renamedFrom: UndefinedOr.map(options.renamed?.[field], rename),
                generation: Array.countBy(retired, Equal.equals(identifier)),
                retype: retypes.has(field),
            });
        });
        super({
            schema,
            name: tableName,
            renamedFrom: Option.map(Option.fromUndefinedOr(options.renamedFrom), rename),
            key,
            columns,
            indexes: [...explicit, ...implicit],
            references: foreignKeys,
            search: Option.map(Option.fromUndefinedOr(options.search), (search) => ({ ...search, columns: Array.map(search.columns, (field) => columns[field]) })),
            withoutRowid: options.withoutRowid ?? false,
            tenant: Option.map(Option.fromUndefinedOr(options.tenant), ({ column, setting }) => ({ column: columns[column], setting })),
            mergeTree: {
                expires: Option.map(Option.fromUndefinedOr(options.mergeTree?.expires), ({ column, after }) => ({ column: rename(column), after: Duration.fromInputUnsafe(after) })),
                version: Option.map(Option.fromUndefinedOr(options.mergeTree?.version), rename),
                codecs: Record.getSomes(Record.mapEntries(columns, (column, field) => [column.name, Option.fromUndefinedOr(options.mergeTree?.codecs?.[field])])),
            },
            retired: { columns: retired, indexes: (options.retiredIndexes ?? []).map((parts) => parts.map(rename)) },
        });
        this.#spec = definition;
    }
    get #compiled() {
        return (this.#queries ??= compileQueries(this, this.#spec.options.documents ?? {}));
    }
    jsonPaths() {
        return Array.filterMap(
            Record.values(this.columns),
            Filter.fromPredicateOption(({ generated }) => Option.filter(generated, Column.Generated.$is('Path')).pipe(Option.map(Struct.get('jsonPath')))),
        );
    }
    rename(transform: (name: string) => string): Table<Shape, Capabilities> {
        return this.#renames.getOrInsertComputed(transform, (next) => new Table<Shape, Capabilities>(this.schema, { ...this.#spec, rename: Function.flow(this.#spec.rename, next) }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFINITIONS]

const parseConditions = (where: Where<Fields>, rename: (name: string) => string): ReturnType<typeof Column.Generated.Where>['where'] =>
    Record.collect(Record.filter(where, Predicate.isNotUndefined), (field, rule) => (rule !== null && 'not' in rule ? { column: rename(field), negated: true, values: Option.fromNullOr(rule.not) } : { column: rename(field), negated: false, values: Option.fromNullOr(rule) }));

// --- [QUERIES]

const invalidate = (name: string) => (rows: readonly unknown[]) => (Array.isReadonlyArrayNonEmpty(rows) ? Effect.serviceOption(Reactivity.Reactivity).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: (reactivity) => reactivity.invalidate([name]) }))) : Effect.void);
const compileQueries = <F extends Fields>(table: Table<F, TableCapabilities>, declaredDocuments: Record.ReadonlyRecord<string, readonly Schema.Decoder<unknown>[] | undefined>) => {
    const fragments = Engine.fragments(table);
    const { columns } = table;
    const keyNames = new Set(table.key);
    const wired = Record.toEntries(columns).map(([field, entry]) => ({ field, entry, wire: Schema.encodeTo(entry.kind === 'blob' ? Schema.NullOr(Schema.Uint8ArrayFromHex) : WireValue)(entry.schema) }));
    const writableEntries = wired.filter(({ entry }) => Option.isNone(entry.generated));
    const keyEntries = wired.filter(({ entry }) => keyNames.has(entry.name));
    const keyFields = keyEntries.map(Struct.get('field'));
    const pickKey = Struct.pick<Record.ReadonlyRecord<string, unknown>, readonly string[]>(keyFields);
    const writableKeyMap = Record.fromIterableWith(writableEntries, ({ field, entry }) => [field, entry.name]);
    const fieldName = Schema.Literals(Record.keys(columns));
    const Batch = Schema.Array(Schema.Struct(Record.fromIterableWith(writableEntries, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(writableKeyMap)));
    const SelectionCodec = Schema.Struct(
        Record.fromIterableWith(wired, ({ field, wire }) => {
            const list = wire.pipe(Schema.NonEmptyArray, Schema.fromJsonString);
            const bound = Schema.encodeTo(ScalarWire)(wire);
            const range = Schema.Struct({ gt: Schema.optionalKey(bound), gte: Schema.optionalKey(bound), lt: Schema.optionalKey(bound), lte: Schema.optionalKey(bound), between: Schema.optionalKey(Schema.Tuple([bound, bound])) }).check(
                Schema.makeFilter((bounds) => Array.isReadonlyArrayNonEmpty(Struct.keys(bounds)), { expected: 'at least one range bound' }),
            );
            return [field, Schema.optionalKey(Schema.Union([list, Schema.Struct({ not: list }), range]))];
        }),
    ).pipe(Schema.encodeKeys(Record.fromIterableWith(wired, ({ field, entry }) => [field, entry.name])));
    const SelectRequest = Schema.Struct({
        where: SelectionCodec,
        order: Schema.Union([fieldName, Schema.Struct({ descending: fieldName })]).pipe(Schema.Array, Schema.optional),
        limit: Schema.optional(Schema.Natural),
        offset: Schema.optional(Schema.Natural),
        per: Schema.optional(fieldName),
    });
    const decodeRow = Schema.decodeUnknownEffect(table.schema);
    const encodeSelect = Schema.encodeEffect(SelectRequest);
    const documentCodecs = Record.filterMap(declaredDocuments, (forms, field) =>
        Option.all([Option.fromUndefinedOr(forms), Record.get(columns, field)]).pipe(
            Option.map(([declaredForms, { schema }]) => Function.flow(Schema.decodeUnknownEffect(Schema.Union([schema, ...declaredForms])), Effect.flatMap(Schema.encodeUnknownEffect(schema)))),
            Result.fromOption(Function.constVoid),
        ),
    );
    const Key = Schema.Struct(Struct.pick<Fields, readonly string[]>(table.schema.fields, keyFields));
    const upgrade = (row: SqlConnection.Row): Effect.Effect<Result.Result<{ readonly row: Schema.Struct.Type<F>; readonly upgraded: boolean }, SqlConnection.Row>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']> =>
        decodeRow(row).pipe(
            Effect.map((decoded) => Result.succeed({ row: decoded, upgraded: false })),
            Effect.catch(() =>
                Effect.all(Record.map(documentCodecs, (codec, field) => codec(row[field]))).pipe(
                    Effect.map((upgradedFields) => ({ ...row, ...upgradedFields })),
                    Effect.matchEffect({
                        onFailure: (failure) => Effect.annotateLogs(Effect.logInfo('row retired: document matches no declared schema', Cause.fail(failure)), { table: table.name, ...pickKey(row) }).pipe(Effect.as(Result.fail(row))),
                        onSuccess: (upgraded) => Effect.map(decodeRow(upgraded), (decoded) => Result.succeed({ row: decoded, upgraded: true })),
                    }),
                ),
            ),
        );
    const buildSelect = (parts: Effect.Success<typeof fragments>, { where, order = [], limit, offset, per }: (typeof SelectRequest)['Encoded']) =>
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
        Result: Schema.Struct({ key: Key, inserted: Schema.BooleanFromBit }),
        execute: ({ rows, kept }) => {
            const held = new Set(kept);
            return Effect.flatMap(fragments, (parts) =>
                parts.upsert(
                    rows,
                    writableEntries
                        .values()
                        .filter(({ field, entry }) => !keyNames.has(entry.name) && !held.has(field))
                        .map(Struct.get('entry'))
                        .toArray(),
                ),
            );
        },
    });
    const persist = (loaded: readonly Effect.Success<ReturnType<typeof upgrade>>[]) =>
        Effect.serviceOption(Engine.Writes).pipe(
            Effect.flatMap(
                Option.match({
                    onNone: () => Effect.void,
                    onSome: (writes) =>
                        Effect.all(
                            [
                                Array.match(Array.getSuccesses(loaded).values().filter(Struct.get('upgraded')).map(Struct.get('row')).toArray(), { onEmpty: () => Effect.void, onNonEmpty: (rows) => upsert({ rows, kept: [] }) }),
                                Effect.forEach(
                                    Array.getFailures(loaded),
                                    Function.flow(
                                        pickKey,
                                        Schema.decodeUnknownEffect(Key),
                                        Effect.map(Record.map(Array.of)),
                                        Effect.flatMap(Schema.encodeEffect(SelectionCodec)),
                                        Effect.flatMap((where) => Effect.flatMap(fragments, (parts) => parts.remove(where))),
                                    ),
                                    { discard: true },
                                ),
                            ],
                            { discard: true },
                        ).pipe(Effect.provideService(Engine.Writes, writes)),
                }),
            ),
        );
    const decodeRows = <E, R, E2, R2>(rows: Effect.Effect<readonly SqlConnection.Row[], E, R>, repair: (loaded: Parameters<typeof persist>[0]) => Effect.Effect<void, E2, R2>) =>
        rows.pipe(
            Effect.flatMap(Effect.forEach(upgrade)),
            Effect.tap(repair),
            Effect.map((loaded) => Array.filterMap(loaded, Result.map(Struct.get('row')))),
        );
    const load = <Req extends Schema.Constraint, E, R, E2 = never, R2 = never>(Request: Req, execute: (request: Req['Encoded']) => Effect.Effect<readonly SqlConnection.Row[], E, R>, repair: (loaded: Parameters<typeof persist>[0]) => Effect.Effect<void, E2, R2> = () => Effect.void) =>
        Function.flow(Schema.encodeEffect(Request), Effect.flatMap(execute), (rows) => decodeRows(rows, repair));
    return {
        pickKey,
        insert: Function.flow(SqlSchema.findNonEmpty({ Request: Batch, Result: table.schema, execute: (encoded) => Effect.flatMap(fragments, (parts) => parts.insert(encoded)) }), Effect.catchTag('NoSuchElementError', Effect.die)),
        ensure: Function.flow(SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: table.schema, execute: (body) => Effect.flatMap(fragments, (parts) => parts.ensure(body)) }), Effect.catchTag('NoSuchElementError', Effect.die)),
        upsert,
        select: load(SelectRequest, (request) => Effect.flatMap(fragments, (parts) => buildSelect(parts, request)), persist),
        update: load(
            Schema.Struct({
                where: SelectionCodec,
                patch: Schema.Struct(Record.fromIterableWith(writableEntries, ({ field, wire }) => [field, Schema.optionalKey(wire)]))
                    .check(Schema.makeFilter((patch) => Array.isReadonlyArrayNonEmpty(Struct.keys(patch)), { expected: 'at least one field to update' }))
                    .pipe(Schema.encodeKeys(writableKeyMap)),
            }),
            ({ where, patch }) => Effect.flatMap(fragments, (parts) => parts.update(where, patch)),
        ),
        remove: load(SelectionCodec, (where) => Effect.flatMap(fragments, (parts) => parts.remove(where))),
        count: Function.flow(SqlSchema.findOne({ Request: SelectionCodec, Result: CountRow, execute: (where) => Effect.flatMap(fragments, (parts) => parts.count(where)) }), Effect.catchTag('NoSuchElementError', Effect.die), Effect.map(Struct.get('count'))),
        exists: Function.flow(SqlSchema.findOneOption({ Request: SelectionCodec, Result: Schema.Unknown, execute: (where) => Effect.flatMap(fragments, (parts) => parts.exists(where)) }), Effect.map(Option.isSome)),
        stream: Function.flow(
            Effect.fnUntraced(function* (request: (typeof SelectRequest)['Type']) {
                const encoded = yield* encodeSelect(request);
                const parts = yield* fragments;
                const statement = buildSelect(parts, encoded);
                return Stream.filterMapEffect(parts.streaming ? statement.stream : Stream.fromIterableEffect(statement), Function.flow(upgrade, Effect.map(Result.map(Struct.get('row')))));
            }),
            Stream.unwrap,
        ),
        resolver: SqlResolver.findById({
            Id: Schema.Struct(Record.fromIterableWith(keyEntries, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(Record.fromIterableWith(keyEntries, ({ field, entry }) => [field, entry.name]))),
            Result: Schema.toType(table.schema),
            ResultId: pickKey,
            execute: (requests) =>
                decodeRows(
                    Effect.flatMap(fragments, (parts) => buildSelect(parts, { where: Record.fromIterableWith(table.key, (column) => [column, Formatter.formatJson(Array.dedupe(requests.map(Struct.get(column))))]) })),
                    persist,
                ),
        }).pipe((byId) => RequestResolver.grouped(byId, (entry) => [Context.get(entry.context, SqlClient.SqlClient), byId.batchKey(entry)])),
        search: Option.map(table.search, (searchable) =>
            SqlSchema.findAll({
                Request: Search,
                Result: Schema.Struct({ row: table.schema, rank: Schema.Finite, highlight: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.fromJsonString, Schema.OptionFromNullOr) }),
                execute: (request) => Effect.flatMap(fragments, (parts) => parts.search(searchable, request)),
            }),
        ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Table };
