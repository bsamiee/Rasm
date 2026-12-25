import { Array, Cause, Context, Data, Duration, Effect, Equal, Filter, Formatter, Function, HashMap, HashSet, Option, Predicate, Record, RequestResolver, Result, Schema, SchemaGetter, Stream, Struct, UndefinedOr } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, SqlResolver, SqlSchema } from 'effect/sql';
import { Column } from '#/schema/column';
import { tableStatements } from '#/schema/statements';
import { SqlDialect } from '#/sql-dialect';

// --- [VALUES] --------------------------------------------------------------------------

const indexMethods = { btree: { suffix: [], orders: true }, gin: { suffix: ['gin'], orders: false }, gist: { suffix: ['gist'], orders: false }, brin: { suffix: ['brin'], orders: false } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Record.ReadonlyRecord<string, Column['schema']>;
type Listed<A> = A | Array.NonEmptyReadonlyArray<A>;
type Constant<F extends Fields, K extends keyof F> = Extract<F[K]['Encoded'], string | number>;
type Where<F extends Fields> = { readonly [K in keyof F & string]?: null | Listed<Constant<F, K>> | { readonly not: null | Listed<Constant<F, K>> } };
type NonNullKey<F extends Fields> = (string extends keyof F ? string : { readonly [K in keyof F]: null extends F[K]['Encoded'] ? never : K }[keyof F]) & keyof F & string;
type TableOptions<F extends Fields> = {
    readonly key?: Array.NonEmptyReadonlyArray<NonNullKey<F>>;
    readonly defaults?: { readonly [K in keyof F]?: Exclude<F[K]['Encoded'], Uint8Array | ArrayBuffer | readonly number[]> };
    readonly generated?: Partial<Record.ReadonlyRecord<keyof F & string, { readonly from: keyof F & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<F> }>>;
    readonly indexes?: readonly { readonly columns: Array.NonEmptyReadonlyArray<(keyof F & string) | { readonly casefold: keyof F & string }>; readonly unique?: true; readonly where?: Where<F>; readonly include?: readonly (keyof F & string)[]; readonly method?: Table['indexes'][number]['method'] }[];
    readonly references?: readonly { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly table: { readonly rename: (transform: Parameters<Table['rename']>[0]) => Pick<Table, 'name' | 'key'> }; readonly onDelete?: Table['references'][number]['onDelete'] }[];
    readonly fulltext?: { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly tokenizer: Option.Option.Value<Table['fulltext']>['tokenizer'] };
    readonly withoutRowid?: true;
    readonly tenant?: { readonly column: NonNullKey<F>; readonly setting: string };
    readonly mergeTree?: { readonly ttl?: { readonly column: NonNullKey<F>; readonly after: Duration.Input }; readonly version?: NonNullKey<F>; readonly codecs?: Partial<Record.ReadonlyRecord<keyof F & string, Array.NonEmptyReadonlyArray<string>>> };
    readonly renamed?: Partial<Record.ReadonlyRecord<keyof F & string, string>>;
    readonly renamedFrom?: string;
    readonly retype?: readonly (keyof F & string)[];
    readonly previousSchemas?: { readonly [K in keyof F & string]?: readonly Schema.Codec<F[K]['Type'], F[K]['Encoded']>[] };
    readonly retired?: readonly string[];
    readonly retiredIndexes?: readonly Array.NonEmptyReadonlyArray<string>[];
};
interface TableCapabilities {
    readonly key?: string;
    readonly generated?: string;
    readonly defaults?: string;
    readonly fulltext?: true;
    readonly tenant?: string;
}
type CapabilitiesOf<F extends Fields, O extends TableOptions<F>> = { readonly key: O extends { readonly key: Array.NonEmptyReadonlyArray<infer K extends string> } ? K : 'id' & keyof F } & (O extends { readonly generated: infer G } ? { readonly generated: keyof G & string } : object) &
    (O extends { readonly defaults: infer D } ? { readonly defaults: keyof D & string } : object) &
    (O extends { readonly fulltext: object } ? { readonly fulltext: true } : object) &
    (O extends { readonly tenant: { readonly column: infer C extends NonNullKey<F> } } ? { readonly tenant: C } : object);
type KeyRecord<F extends Fields, C extends TableCapabilities> = Schema.Struct.Type<Pick<F, Extract<C['key'], keyof F>>>;
type Named<C extends TableCapabilities, Key extends 'generated' | 'defaults'> = C extends Record.ReadonlyRecord<Key, infer Name extends string> ? Name : never;
type InsertRow<F extends Fields, C extends TableCapabilities> = Schema.Struct.Type<Omit<F, Named<C, 'generated'> | Named<C, 'defaults'>>> & { readonly [K in Named<C, 'defaults'> & keyof F]?: F[K]['Type'] };
type Selection<F extends Fields> = {
    readonly [K in keyof F & string]?:
        | Exclude<F[K]['Type'], readonly unknown[]>
        | Array.NonEmptyReadonlyArray<F[K]['Type']>
        | { readonly not: Exclude<F[K]['Type'], readonly unknown[]> | Array.NonEmptyReadonlyArray<F[K]['Type']> }
        | { readonly gt?: Exclude<F[K]['Type'], null>; readonly gte?: Exclude<F[K]['Type'], null>; readonly lt?: Exclude<F[K]['Type'], null>; readonly lte?: Exclude<F[K]['Type'], null>; readonly between?: readonly [Exclude<F[K]['Type'], null>, Exclude<F[K]['Type'], null>] };
};
type SelectParams<F extends Fields> = { readonly order?: readonly ((keyof F & string) | { readonly descending: keyof F & string })[] } & ({ readonly limit?: number; readonly offset?: number; readonly per?: never } | { readonly limit: number; readonly offset?: number; readonly per: keyof F & string });

const ReferentialAction = Schema.Literals(['NO ACTION', 'RESTRICT', 'CASCADE', 'SET NULL', 'SET DEFAULT']);
const ScalarWire = Schema.Union([Schema.String, Schema.Finite]);
const WireValue = Schema.NullOr(ScalarWire);
const CountRow = Schema.Struct({ count: Schema.Union([Schema.Int, Schema.FiniteFromString]) });
const SearchRequest = Schema.Struct({ text: Schema.String, limit: Schema.Natural, marks: Schema.optional(Schema.Struct({ open: Schema.String, close: Schema.String })) });
class Table<const Shape extends Fields = Fields, Capabilities extends TableCapabilities = object> extends Data.Class<{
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
        readonly method: keyof typeof indexMethods;
        readonly parts: readonly string[];
    }[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string; readonly key: Array.NonEmptyReadonlyArray<string>; readonly onDelete: typeof ReferentialAction.Type }[];
    readonly fulltext: Option.Option<{ readonly columns: Array.NonEmptyReadonlyArray<Column>; readonly tokenizer: Data.TaggedEnum<{ Trigram: object; Words: { readonly configuration: string; readonly filters: readonly string[]; readonly tokenize: string } }> }>;
    readonly withoutRowid: boolean;
    readonly tenant: Option.Option<{ readonly column: Column; readonly setting: string }>;
    readonly mergeTree: { readonly ttl: Option.Option<{ readonly column: string; readonly after: Duration.Duration }>; readonly version: Option.Option<string>; readonly codecs: Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>> };
    readonly retired: { readonly columns: readonly string[]; readonly indexes: readonly (readonly string[])[] };
}> {
    static readonly ReferentialAction = ReferentialAction;
    static readonly Tokenizer = Data.taggedEnum<Option.Option.Value<Table['fulltext']>['tokenizer']>();
    static readonly Bytes = Schema.Union([Schema.Uint8Array, Schema.instanceOf(ArrayBuffer, { expected: ArrayBuffer.name }), Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 0xff })))]).pipe(
        Schema.decodeTo(Schema.Uint8Array, { decode: SchemaGetter.transform((bytes) => (Predicate.isUint8Array(bytes) ? bytes : new Uint8Array(bytes))), encode: SchemaGetter.passthroughSubtype() }),
    );
    static readonly Uuid = Schema.String.check(Schema.isUUID(7), Schema.isLowercased());
    static readonly make = <const F extends Fields, const O extends TableOptions<F> = object>(name: string, fields: F, ...[options]: 'id' extends NonNullKey<F> ? readonly [options?: O] : readonly [options: O & { readonly key: Array.NonEmptyReadonlyArray<NonNullKey<F>> }]): Table<F, CapabilitiesOf<F, O>> =>
        new Table<F, CapabilitiesOf<F, O>>(Schema.Struct(fields), { name, options: options ?? {}, rename: Function.identity });

    readonly #spec: ConstructorParameters<typeof Table<Shape, Capabilities>>[1];
    #compiled: ReturnType<typeof compileQueries<Shape>> | undefined;
    readonly #renames = new WeakMap<(name: string) => string, Table<Shape, Capabilities>>([[Function.identity, this]]);
    declare readonly '~capabilities': Capabilities;
    constructor(schema: Schema.Struct<Shape>, spec: { readonly name: string; readonly options: TableOptions<Shape>; readonly rename: (name: string) => string }) {
        const { name, options, rename } = spec;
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
            return { keys, unique, include: include.map(rename), where: parseConditions(where, rename), method, parts: [...keys.map(Struct.get('column')), ...indexMethods[method].suffix] };
        });
        const orders = [key, ...explicit.filter(({ method }) => indexMethods[method].orders).map(({ keys }) => Array.takeWhile(keys, ({ casefold }) => !casefold).map(Struct.get('column')))];
        const implicit = foreignKeys
            .filter(({ columns }) => !orders.some((order) => Equal.equals(Array.take(order, columns.length), columns)))
            .map(({ columns }): Table['indexes'][number] => ({ keys: Array.map(columns, (column) => ({ column, casefold: false })), unique: false, include: [], where: [], method: 'btree', parts: columns }));
        const columns = Record.map<keyof Shape & string, Shape[keyof Shape & string], Column>(schema.fields, (fieldSchema, field) => {
            const identifier = rename(field);
            return Column.make(identifier, fieldSchema, {
                default: options.defaults?.[field],
                generated: UndefinedOr.map(options.generated?.[field], (generated: { readonly from: keyof Shape & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<Shape> }) =>
                    'where' in generated ? Column.Generated.Where({ where: parseConditions(generated.where, rename) }) : Column.Generated.Path({ ...generated, from: rename(generated.from), jsonPath: ['$', ...generated.path.map((segment) => Formatter.formatJson(segment))].join('.') }),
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
            fulltext: Option.map(Option.fromUndefinedOr(options.fulltext), (fulltext) => ({ ...fulltext, columns: Array.map(fulltext.columns, (field) => columns[field]) })),
            withoutRowid: options.withoutRowid ?? false,
            tenant: Option.map(Option.fromUndefinedOr(options.tenant), ({ column, setting }) => ({ column: columns[column], setting })),
            mergeTree: {
                ttl: Option.map(Option.fromUndefinedOr(options.mergeTree?.ttl), ({ column, after }) => ({ column: rename(column), after: Duration.fromInputUnsafe(after) })),
                version: Option.map(Option.fromUndefinedOr(options.mergeTree?.version), rename),
                codecs: Record.getSomes(Record.mapEntries(columns, (column, field) => [column.name, Option.fromUndefinedOr(options.mergeTree?.codecs?.[field])])),
            },
            retired: { columns: retired, indexes: (options.retiredIndexes ?? []).map((parts) => parts.map(rename)) },
        });
        this.#spec = spec;
    }
    get #queries() {
        return (this.#compiled ??= compileQueries(this, this.#spec.options));
    }
    #written<A extends readonly unknown[], E, R>(operation: string, rows: Effect.Effect<A, E, R>) {
        return rows.pipe(
            Effect.tap((changed) => (Array.isReadonlyArrayNonEmpty(changed) ? Effect.flatMap(Effect.serviceOption(Reactivity.Reactivity), Option.match({ onNone: () => Effect.void, onSome: (reactivity) => reactivity.invalidate([this.name]) })) : Effect.void)),
            Effect.withSpan(`Table.${operation}`),
        );
    }

    // --- [WRITES]

    insert(rows: Array.NonEmptyReadonlyArray<InsertRow<Shape, Capabilities>>) {
        return this.#written('insert', this.#queries.insert(rows));
    }
    upsert(rows: Array.NonEmptyReadonlyArray<InsertRow<Shape, Capabilities>>, { keep = [] }: { readonly keep?: readonly (keyof InsertRow<Shape, Capabilities> & string)[] | undefined } = {}) {
        return this.#written('upsert', this.#queries.upsert(rows, keep));
    }
    ensure(rows: Array.NonEmptyReadonlyArray<InsertRow<Shape, Capabilities>>) {
        return this.#written('ensure', this.#queries.ensure(rows));
    }
    update(where: Selection<Shape>, patch: Partial<InsertRow<Shape, Capabilities>>) {
        return this.#written('update', this.#queries.update({ where, patch }));
    }
    delete(where: Selection<Shape>) {
        return this.#written('delete', this.#queries.delete(where));
    }

    // --- [READS]

    resolver(): RequestResolver.RequestResolver<SqlResolver.SqlRequest<KeyRecord<Shape, Capabilities>, Schema.Struct.Type<Shape>, SqlError.SqlError | Cause.NoSuchElementError | Schema.SchemaError, SqlDialect | SqlClient.SqlClient | Schema.Struct<Shape>['DecodingServices']>> {
        return this.#queries.resolver;
    }
    get(key: KeyRecord<Shape, Capabilities>) {
        return SqlResolver.request(key, this.resolver()).pipe(Effect.catchNoSuchElement, Effect.withSpan('Table.get'));
    }
    select(where: Selection<Shape> = {}, options: SelectParams<Shape> = {}) {
        return this.#queries.select({ where, ...options }).pipe(Effect.withSpan('Table.select'));
    }
    count(where: Selection<Shape> = {}) {
        return this.#queries.count(where).pipe(Effect.withSpan('Table.count'));
    }
    exists(where: Selection<Shape> = {}) {
        return this.#queries.exists(where).pipe(Effect.withSpan('Table.exists'));
    }
    stream(where: Selection<Shape> = {}, options: SelectParams<Shape> = {}) {
        return this.#queries.stream({ where, ...options });
    }
    watch(where: Selection<Shape> = {}, options: SelectParams<Shape> = {}) {
        return Stream.unwrap(SqlClient.SqlClient.useSync((sql) => sql.reactive([this.name], this.select(where, options))));
    }
    search(this: Table<Shape, Capabilities & { readonly fulltext: true }>, request: typeof SearchRequest.Type) {
        return this.#queries.search.pipe(
            Effect.fromOption,
            Effect.orDie,
            Effect.flatMap((find) => find(request)),
            Effect.withSpan('Table.search'),
        );
    }

    // --- [TENANCY]

    withTenant<A, E, R>(this: Table<Shape, Capabilities & { readonly tenant: keyof Shape & string }>, id: Shape[Extract<Capabilities['tenant'], keyof Shape>]['Type'], effect: Effect.Effect<A, E, R>) {
        return Effect.gen({ self: this }, function* () {
            const { column, setting } = yield* this.tenant.pipe(Effect.fromOption, Effect.orDie);
            const [{ tenant }, encoded] = yield* Effect.all([SqlDialect.withCapabilities<'tenant'>(), Schema.encodeEffect(column.schema)(id)]);
            return yield* tenant(setting, encoded, effect);
        }).pipe(Effect.withSpan('Table.withTenant'));
    }

    // --- [DECLARATION]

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

const parseConditions = (where: Where<Fields>, rename: (name: string) => string): Table['indexes'][number]['where'] =>
    Record.collect(Record.filter(where, Predicate.isNotUndefined), (field, rule) => {
        const [negated, values] = Predicate.hasProperty(rule, 'not') ? ([true, rule.not] as const) : ([false, rule] as const);
        return { column: rename(field), negated, values: Option.map(Option.fromNullOr(values), (listed) => (Predicate.isString(listed) || Predicate.isNumber(listed) ? Array.of(listed) : listed)) };
    });

const compileQueries = <F extends Fields>(
    table: Pick<Table<F>, 'schema' | 'name' | 'key' | 'columns' | 'fulltext'>,
    { defaults = {}, previousSchemas = {} }: { readonly defaults?: Record.ReadonlyRecord<string, unknown>; readonly previousSchemas?: Record.ReadonlyRecord<string, readonly Schema.Decoder<unknown>[] | undefined> },
) => {
    const statementsOf = Function.memoize((rows: SqlDialect['Service']['rows']) => Function.memoize((sql: SqlClient.SqlClient) => tableStatements(table, sql, rows)));
    const statements = Effect.map(Effect.all([SqlDialect, SqlClient.SqlClient]), ([{ rows }, sql]) => statementsOf(rows)(sql));
    const { columns } = table;
    const keyNames = new Set(table.key);
    const wired = Record.toEntries(columns).map(([field, entry]) => ({ field, entry, wire: Schema.encodeTo(entry.kind === 'blob' ? Schema.NullOr(Schema.Uint8ArrayFromHex) : WireValue)(entry.schema) }));
    const writable = wired.filter(({ entry }) => Option.isNone(entry.generated));
    const keyed = wired.filter(({ entry }) => keyNames.has(entry.name));
    const keyFields = keyed.map(Struct.get('field'));
    const pickKey = Struct.pick<Record.ReadonlyRecord<string, unknown>, readonly string[]>(keyFields);
    const writableNames = Record.fromIterableWith(writable, ({ field, entry }) => [field, entry.name]);
    const fieldName = Schema.Literals(Record.keys(columns));
    const decodeRow = Schema.decodeUnknownEffect(table.schema);
    const defaultValues = Record.filterMap(defaults, (encoded, field) => Option.flatMap(Record.get(columns, field), ({ schema }) => Schema.decodeUnknownOption(schema)(encoded)).pipe(Result.fromOption(Function.constVoid)));
    const complete = <Row extends object>(rows: Array.NonEmptyReadonlyArray<Row>) => Array.map(rows, (row) => ({ ...defaultValues, ...row }));

    const Batch = Schema.Array(Schema.Struct(Record.fromIterableWith(writable, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(writableNames)));
    const Key = Schema.Struct(Struct.pick<Fields, readonly string[]>(table.schema.fields, keyFields));
    const Selected = Schema.Struct(
        Record.fromIterableWith(wired, ({ field, entry, wire }) => {
            const list = wire.pipe(Schema.NonEmptyArray, Schema.fromJsonString);
            const listed = Schema.Union([list, list.pipe(Schema.decodeTo(Schema.toType(entry.schema), { decode: SchemaGetter.transform(Array.headNonEmpty), encode: SchemaGetter.transform(Array.of) }))]);
            const bound = Schema.encodeTo(ScalarWire)(wire);
            const range = Schema.Struct({ gt: Schema.optionalKey(bound), gte: Schema.optionalKey(bound), lt: Schema.optionalKey(bound), lte: Schema.optionalKey(bound), between: Schema.optionalKey(Schema.Tuple([bound, bound])) }).check(
                Schema.makeFilter((bounds) => Array.isReadonlyArrayNonEmpty(Struct.keys(bounds)), { expected: 'at least one range bound' }),
            );
            return [field, Schema.optionalKey(Schema.Union([listed, Schema.Struct({ not: listed }), range]))];
        }),
    ).pipe(Schema.encodeKeys(Record.fromIterableWith(wired, ({ field, entry }) => [field, entry.name])));
    const SelectRequest = Schema.Struct({ where: Selected, order: Schema.Union([fieldName, Schema.Struct({ descending: fieldName })]).pipe(Schema.Array, Schema.optional), limit: Schema.optional(Schema.Natural), offset: Schema.optional(Schema.Natural), per: Schema.optional(fieldName) });

    const rewrites = Record.filterMap(previousSchemas, (previous, field) =>
        Option.all([Option.fromUndefinedOr(previous), Record.get(columns, field)]).pipe(
            Option.map(([schemas, { schema }]) => Function.flow(Schema.decodeUnknownEffect(Schema.Union([schema, ...schemas])), Effect.flatMap(Schema.encodeUnknownEffect(schema)))),
            Result.fromOption(Function.constVoid),
        ),
    );
    const upgrade = (row: SqlConnection.Row): Effect.Effect<Result.Result<{ readonly row: Schema.Struct.Type<F>; readonly upgraded: boolean }, SqlConnection.Row>, Schema.SchemaError, Schema.Struct<F>['DecodingServices']> =>
        decodeRow(row).pipe(
            Effect.map((decoded) => Result.succeed({ row: decoded, upgraded: false })),
            Effect.catch(() =>
                Effect.all(Record.map(rewrites, (rewrite, field) => rewrite(row[field]))).pipe(
                    Effect.matchEffect({
                        onFailure: (failure) => Effect.annotateLogs(Effect.logInfo('document matches no declared schema', Cause.fail(failure)), { table: table.name, ...pickKey(row) }).pipe(Effect.as(Result.fail(row))),
                        onSuccess: (rewritten) => Effect.map(decodeRow({ ...row, ...rewritten }), (decoded) => Result.succeed({ row: decoded, upgraded: true })),
                    }),
                ),
            ),
        );
    const build = (built: Effect.Success<typeof statements>, { where, order = [], limit, offset, per }: (typeof SelectRequest)['Encoded']) =>
        built.select({
            where,
            order: Array.filterMap(
                order,
                Filter.fromPredicateOption((entry) => Option.map(Record.get(columns, Predicate.isString(entry) ? entry : entry.descending), ({ name }) => ({ name, descending: !Predicate.isString(entry) }))),
            ),
            limit: Option.fromUndefinedOr(limit),
            offset: Option.fromUndefinedOr(offset),
            per: Option.flatMap(Option.fromUndefinedOr(per), (field) => Option.map(Record.get(columns, field), Struct.get('name'))),
        });
    const write = SqlSchema.findAll({
        Request: Schema.Struct({ rows: Schema.fromJsonString(Batch.check(Schema.makeFilter((rows) => HashSet.size(HashSet.fromIterable(rows.map(pickKey))) === rows.length, { expected: 'rows with distinct keys' }))), keep: Schema.Array(Schema.String) }),
        Result: Schema.Struct({ key: Key, inserted: Schema.BooleanFromBit }),
        execute: ({ rows, keep }) => {
            const kept = new Set(keep);
            return Effect.flatMap(statements, (built) => built.upsert(rows, writable.filter(({ field, entry }) => !keyNames.has(entry.name) && !kept.has(field)).map(Struct.get('entry'))));
        },
    });
    const retire = Function.flow(
        pickKey,
        Schema.decodeUnknownEffect(Key),
        Effect.flatMap(Schema.encodeEffect(Selected)),
        Effect.flatMap((where) => Effect.flatMap(statements, (built) => built.delete(where))),
    );
    const persist = (loaded: readonly Effect.Success<ReturnType<typeof upgrade>>[]) => {
        const upgraded = Array.getSuccesses(loaded).flatMap((read) => (read.upgraded ? [read.row] : []));
        const repairs = [...(Array.isReadonlyArrayNonEmpty(upgraded) ? [write({ rows: upgraded, keep: [] })] : []), ...Array.getFailures(loaded).map((row) => retire(row))];
        return Array.isReadonlyArrayEmpty(repairs) ? Effect.void : SqlDialect.use(({ writes, ...dialect }) => (writes === undefined ? Effect.void : Effect.all(repairs, { discard: true }).pipe(Effect.provideService(SqlDialect.withCapabilities<'writes'>(), { ...dialect, writes }))));
    };
    const decodeRows = <E, R, E2, R2>(rows: Effect.Effect<readonly SqlConnection.Row[], E, R>, repair: (loaded: Parameters<typeof persist>[0]) => Effect.Effect<void, E2, R2>) =>
        rows.pipe(
            Effect.flatMap(Effect.forEach(upgrade)),
            Effect.tap(repair),
            Effect.map((loaded) => Array.getSuccesses(loaded).map(Struct.get('row'))),
        );
    const load = <Req extends Schema.Constraint, E, R, E2 = never, R2 = never>(Request: Req, execute: (request: Req['Encoded']) => Effect.Effect<readonly SqlConnection.Row[], E, R>, repair: (loaded: Parameters<typeof persist>[0]) => Effect.Effect<void, E2, R2> = () => Effect.void) =>
        Function.flow(Schema.encodeEffect(Request), Effect.flatMap(execute), (rows) => decodeRows(rows, repair));
    return {
        insert: Function.flow(complete, SqlSchema.findNonEmpty({ Request: Batch, Result: table.schema, execute: (rows) => Effect.flatMap(statements, (built) => built.insert(rows)) }), Effect.catchTag('NoSuchElementError', Effect.die)),
        ensure: Function.flow(complete, SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: table.schema, execute: (body) => Effect.flatMap(statements, (built) => built.ensure(body)) }), Effect.catchTag('NoSuchElementError', Effect.die)),
        upsert: <Row extends object>(rows: Array.NonEmptyReadonlyArray<Row>, keep: readonly string[]) => {
            const offered = complete(rows);
            const byKey = HashMap.fromIterable(offered.map((row) => [pickKey(row), row] as const));
            return Effect.map(
                write({ rows: offered, keep }),
                Array.map(({ key, inserted }) => ({ row: HashMap.getUnsafe(byKey, key), inserted })),
            );
        },
        select: load(SelectRequest, (request) => Effect.flatMap(statements, (built) => build(built, request)), persist),
        update: load(
            Schema.Struct({
                where: Selected,
                patch: Schema.Struct(Record.fromIterableWith(writable, ({ field, wire }) => [field, Schema.optionalKey(wire)]))
                    .check(Schema.makeFilter((patch) => Array.isReadonlyArrayNonEmpty(Struct.keys(patch)), { expected: 'at least one field to update' }))
                    .pipe(Schema.encodeKeys(writableNames)),
            }),
            ({ where, patch }) => Effect.flatMap(statements, (built) => built.update(where, patch)),
        ),
        delete: load(Selected, (where) => Effect.flatMap(statements, (built) => built.delete(where))),
        count: Function.flow(SqlSchema.findOne({ Request: Selected, Result: CountRow, execute: (where) => Effect.flatMap(statements, (built) => built.count(where)) }), Effect.catchTag('NoSuchElementError', Effect.die), Effect.map(Struct.get('count'))),
        exists: Function.flow(SqlSchema.findOneOption({ Request: Selected, Result: Schema.Unknown, execute: (where) => Effect.flatMap(statements, (built) => built.exists(where)) }), Effect.map(Option.isSome)),
        stream: Function.flow(
            Effect.fnUntraced(function* (request: (typeof SelectRequest)['Type']) {
                const [encoded, built] = yield* Effect.all([Schema.encodeEffect(SelectRequest)(request), statements]);
                const statement = build(built, encoded);
                return Stream.filterMapEffect(built.streaming ? statement.stream : Stream.fromIterableEffect(statement), Function.flow(upgrade, Effect.map(Result.map(Struct.get('row')))));
            }),
            Stream.unwrap,
        ),
        resolver: SqlResolver.findById({
            Id: Schema.Struct(Record.fromIterableWith(keyed, ({ field, wire }) => [field, wire])).pipe(Schema.encodeKeys(Record.fromIterableWith(keyed, ({ field, entry }) => [field, entry.name]))),
            Result: Schema.toType(table.schema),
            ResultId: pickKey,
            execute: (requests) =>
                decodeRows(
                    Effect.flatMap(statements, (built) => build(built, { where: Record.fromIterableWith(table.key, (column) => [column, Formatter.formatJson(Array.dedupe(requests.map(Struct.get(column))))]) })),
                    persist,
                ),
        }).pipe((byId) => RequestResolver.grouped(byId, (entry) => [Context.get(entry.context, SqlClient.SqlClient), byId.batchKey(entry)])),
        search: Option.map(table.fulltext, (fulltext) =>
            SqlSchema.findAll({
                Request: SearchRequest,
                Result: Schema.Struct({ row: table.schema, rank: Schema.Finite, highlight: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.fromJsonString, Schema.OptionFromNullOr) }),
                execute: (request) => Effect.flatMap(statements, (built) => built.search(fulltext, request)),
            }),
        ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Table };
