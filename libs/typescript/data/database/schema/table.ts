import { Array, Cause, Context, Data, Duration, Effect, Equal, Filter, Formatter, Function, HashMap, HashSet, Option, Predicate, Record, RequestResolver, Schema, SchemaGetter, Stream, Struct } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, SqlResolver, SqlSchema, type Statement } from 'effect/sql';
import { Column } from '#/schema/column';
import { TableDefinition } from '#/schema/table-definition';
import { tableStatements } from '#/schema/table-statements';
import { SqlDialect } from '#/sql-dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Record.ReadonlyRecord<string, Column['schema']>;
type OneOrMany<A> = A | Array.NonEmptyReadonlyArray<A>;
type Constant<F extends Fields, K extends keyof F> = Extract<F[K]['Encoded'], string | number>;
type Where<F extends Fields> = { readonly [K in keyof F & string]?: null | OneOrMany<Constant<F, K>> | { readonly not: null | OneOrMany<Constant<F, K>> } };
type NonNullKey<F extends Fields> = (string extends keyof F ? string : { readonly [K in keyof F]: null extends F[K]['Encoded'] ? never : K }[keyof F]) & keyof F & string;
interface TableOptions<F extends Fields = Fields> {
    readonly key?: Array.NonEmptyReadonlyArray<NonNullKey<F>>;
    readonly defaults?: { readonly [K in keyof F]?: Exclude<F[K]['Encoded'], Uint8Array | ArrayBuffer | readonly number[]> };
    readonly generated?: Readonly<Partial<Record<keyof F & string, { readonly from: keyof F & string; readonly path: Array.NonEmptyReadonlyArray<string> } | { readonly where: Where<F> }>>>;
    readonly indexes?: readonly { readonly columns: Array.NonEmptyReadonlyArray<(keyof F & string) | { readonly casefold: keyof F & string }>; readonly unique?: true; readonly where?: Where<F>; readonly include?: readonly (keyof F & string)[]; readonly method?: TableDefinition['indexes'][number]['method'] }[];
    readonly references?: readonly { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly table: Pick<Table, 'name' | 'key'>; readonly onDelete?: TableDefinition['references'][number]['onDelete'] }[];
    readonly fulltext?: { readonly columns: Array.NonEmptyReadonlyArray<keyof F & string>; readonly tokenizer: Option.Option.Value<TableDefinition['fulltext']>['tokenizer'] };
    readonly withoutRowid?: true;
    readonly tenant?: { readonly column: NonNullKey<F>; readonly setting: string };
    readonly mergeTree?: { readonly ttl?: { readonly column: NonNullKey<F>; readonly after: Duration.Input }; readonly version?: NonNullKey<F>; readonly codecs?: Readonly<Partial<Record<keyof F & string, Array.NonEmptyReadonlyArray<string>>>> };
    readonly previousNames?: Readonly<Partial<Record<keyof F & string, string>>>;
    readonly renamedFrom?: string;
    readonly retype?: readonly (keyof F & string)[];
    readonly previousSchemas?: { readonly [K in keyof F & string]?: readonly Schema.Codec<F[K]['Type'], F[K]['Encoded']>[] };
    readonly unreadable?: 'fail' | 'omit' | 'delete';
    readonly retired?: readonly string[];
    readonly retiredIndexes?: readonly Array.NonEmptyReadonlyArray<string>[];
}
type UnknownOptions<O> = Readonly<Record<Exclude<keyof O, keyof TableOptions>, never>>;
type Declared<F extends Fields, O, Option extends string> = Option extends keyof O ? keyof O[Option] & keyof F & string : never;
type KeyRow<F extends Fields, O> = Schema.Struct.Type<Pick<F, keyof F & (O extends { readonly key: Array.NonEmptyReadonlyArray<infer Part> } ? Part : 'id')>>;
type InsertRow<F extends Fields, O> = Schema.Struct.Type<Omit<F, Declared<F, O, 'generated' | 'defaults'>>> & Partial<Schema.Struct.Type<Pick<F, Declared<F, O, 'defaults'>>>>;
type Selection<F extends Fields> = {
    readonly [K in keyof F & string]?:
        | OneOrMany<F[K]['Type']>
        | { readonly not?: OneOrMany<F[K]['Type']>; readonly gt?: Exclude<F[K]['Type'], null>; readonly gte?: Exclude<F[K]['Type'], null>; readonly lt?: Exclude<F[K]['Type'], null>; readonly lte?: Exclude<F[K]['Type'], null>; readonly between?: readonly [Exclude<F[K]['Type'], null>, Exclude<F[K]['Type'], null>] };
};
type SelectOptions<F extends Fields> = { readonly order?: readonly ((keyof F & string) | { readonly descending: keyof F & string })[] } & ({ readonly limit?: number; readonly offset?: number; readonly per?: never } | { readonly limit: number; readonly offset?: number; readonly per: keyof F & string });

const Scalar = Schema.Union([Schema.String, Schema.Finite]);

class Table<const Shape extends Fields = Fields, Options = object> {
    static readonly Tokenizer = Data.taggedEnum<Option.Option.Value<TableDefinition['fulltext']>['tokenizer']>();
    static readonly Bytes = Schema.Union([Schema.Uint8Array, Schema.instanceOf(ArrayBuffer, { expected: ArrayBuffer.name }), Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 0xff })))]).pipe(
        Schema.decodeTo(Schema.Uint8Array, { decode: SchemaGetter.transform((bytes) => (Predicate.isUint8Array(bytes) ? bytes : new Uint8Array(bytes))), encode: SchemaGetter.passthroughSubtype() }),
    );
    static readonly Uuid = Schema.String.check(Schema.isUUID(7), Schema.isLowercased());
    static readonly make = <const F extends Fields, const O extends TableOptions<F> = object>(name: string, fields: F, ...[options]: 'id' extends NonNullKey<F> ? readonly [options?: O & UnknownOptions<O>] : readonly [options: O & UnknownOptions<O> & { readonly key: Array.NonEmptyReadonlyArray<NonNullKey<F>> }]) =>
        new Table<F, O>(name, Schema.Struct(fields), options ?? {});

    readonly name: string;
    readonly schema: Schema.Struct<Shape>;
    readonly key: Array.NonEmptyReadonlyArray<string>;
    readonly #options: TableOptions<Shape>;
    #inferred: Record.ReadonlyRecord<keyof Shape & string, ReturnType<typeof Column.infer>> | undefined;
    #queries: ReturnType<typeof compileQueries<Shape>> | undefined;
    declare readonly '~options': Options;
    private constructor(name: string, schema: Schema.Struct<Shape>, options: TableOptions<Shape>) {
        this.name = name;
        this.schema = schema;
        this.key = options.key ?? ['id'];
        this.#options = options;
    }
    get #stored() {
        return (this.#inferred ??= Record.map<keyof Shape & string, Shape[keyof Shape & string], ReturnType<typeof Column.infer>>(this.schema.fields, Column.infer));
    }
    get #compiled() {
        return (this.#queries ??= compileQueries(this.schema, this.define(), this.#options));
    }
    #traced<A, E, R>(operation: string, effect: Effect.Effect<A, E, R>) {
        return Effect.withSpan(effect, `Table.${operation}`, { attributes: { table: this.name } });
    }
    #invalidateAfter<A extends readonly unknown[], E, R>(operation: string, rows: Effect.Effect<A, E, R>) {
        return this.#traced(
            operation,
            Effect.tap(rows, (changed) => Effect.flatMap(Effect.serviceOption(Reactivity.Reactivity), Option.match({ onNone: () => Effect.void, onSome: (reactivity) => (Array.isReadonlyArrayNonEmpty(changed) ? reactivity.invalidate([this.name]) : Effect.void) }))),
        );
    }

    // --- [WRITES]

    insert(rows: Array.NonEmptyReadonlyArray<InsertRow<Shape, Options>>) {
        return this.#invalidateAfter('insert', this.#compiled.insert(rows));
    }
    upsert(rows: Array.NonEmptyReadonlyArray<InsertRow<Shape, Options>>, { keep = [] }: { readonly keep?: readonly (keyof InsertRow<Shape, Options> & string)[] | undefined } = {}) {
        return this.#invalidateAfter('upsert', this.#compiled.upsert(rows, keep));
    }
    ensure(rows: Array.NonEmptyReadonlyArray<InsertRow<Shape, Options>>) {
        return this.#invalidateAfter('ensure', this.#compiled.ensure(rows));
    }
    update(where: Selection<Shape>, patch: Partial<InsertRow<Shape, Options>>) {
        return this.#invalidateAfter('update', this.#compiled.update({ where, patch }));
    }
    delete(where: Selection<Shape>) {
        return this.#invalidateAfter('delete', this.#compiled.delete(where));
    }

    // --- [READS]

    resolver(): RequestResolver.RequestResolver<SqlResolver.SqlRequest<KeyRow<Shape, Options>, Schema.Struct.Type<Shape>, SqlError.SqlError | Cause.NoSuchElementError | Schema.SchemaError, SqlDialect | SqlClient.SqlClient | Schema.Struct<Shape>['DecodingServices']>> {
        return this.#compiled.resolver;
    }
    get(key: KeyRow<Shape, Options>) {
        return this.#traced('get', Effect.catchNoSuchElement(SqlResolver.request(key, this.resolver())));
    }
    select(where: Selection<Shape> = {}, options: SelectOptions<Shape> = {}) {
        return this.#traced('select', this.#compiled.select({ where, ...options }));
    }
    count(where: Selection<Shape> = {}) {
        return this.#traced('count', this.#compiled.count(where));
    }
    exists(where: Selection<Shape> = {}) {
        return this.#traced('exists', this.#compiled.exists(where));
    }
    stream(where: Selection<Shape> = {}, options: SelectOptions<Shape> = {}) {
        return Stream.withSpan(this.#compiled.stream({ where, ...options }), 'Table.stream', { attributes: { table: this.name } });
    }
    watch(where: Selection<Shape> = {}, options: SelectOptions<Shape> = {}) {
        return Stream.unwrap(SqlClient.SqlClient.useSync((sql) => sql.reactive([this.name], this.select(where, options)))).pipe(Stream.withSpan('Table.watch', { attributes: { table: this.name } }));
    }
    search(this: Table<Shape, Pick<Options, Extract<keyof Options, 'key'>> & { readonly fulltext: object }>, request: { readonly text: string; readonly limit: number; readonly where?: Selection<Shape>; readonly marks?: { readonly open: string; readonly close: string } }) {
        return this.#traced('search', this.#compiled.search(request));
    }

    // --- [STATEMENTS]

    get statement() {
        const { statement } = this.#compiled;
        return {
            select: (where: Selection<Shape> = {}, options: SelectOptions<Shape> = {}) => statement.select({ where, ...options }),
            count: (where: Selection<Shape> = {}) => statement.count(where),
            exists: (where: Selection<Shape> = {}) => statement.exists(where),
            insert: (rows: Array.NonEmptyReadonlyArray<InsertRow<Shape, Options>>) => statement.insert(rows),
            update: (where: Selection<Shape>, patch: Partial<InsertRow<Shape, Options>>) => statement.update({ where, patch }),
            delete: (where: Selection<Shape>) => statement.delete(where),
        };
    }

    // --- [TENANCY]

    withTenant<Tenant extends keyof Shape & string, A, E, R>(this: Table<Shape, Options & { readonly tenant: { readonly column: Tenant } }>, id: Shape[Tenant]['Type'], effect: Effect.Effect<A, E, R>) {
        return this.#traced(
            'withTenant',
            Effect.gen({ self: this }, function* () {
                const { column, setting } = yield* Effect.orDie(Effect.fromOption(this.#compiled.tenant));
                const [{ tenant }, value] = yield* Effect.all([SqlDialect.withCapabilities<'tenant'>(), Schema.encodeEffect(column.schema)(id)]);
                return yield* tenant(setting, value, effect);
            }),
        );
    }

    // --- [DECLARATION]

    jsonPaths() {
        return Array.filterMap(
            this.define().columns,
            Filter.fromPredicateOption(({ generated }) => Option.filter(generated, Column.Generated.$is('Path')).pipe(Option.map(Struct.get('jsonPath')))),
        );
    }
    define(rename: (name: string) => string = Function.identity): TableDefinition {
        const { defaults, generated, indexes = [], references = [], fulltext, withoutRowid = false, tenant, mergeTree: { ttl, version, codecs = {} } = {}, previousNames, renamedFrom, retype = [], retired = [], retiredIndexes = [] } = this.#options;
        const key = Array.map(this.key, rename);
        const retiredColumns = retired.map(rename);
        const conditions = (where: Where<Fields>) =>
            Record.collect(Record.filter(where, Predicate.isNotUndefined), (field, rule) => {
                const [negated, values] = Predicate.hasProperty(rule, 'not') ? ([true, rule.not] as const) : ([false, rule] as const);
                return { column: rename(field), negated, values: Option.map(Option.fromNullOr(values), (allowed) => (Predicate.isString(allowed) || Predicate.isNumber(allowed) ? Array.of(allowed) : allowed)) };
            });
        const columns = Record.map(this.#stored, (stored, field) => {
            const name = rename(field);
            return new Column({
                ...stored,
                name,
                default: Option.fromNullishOr(defaults?.[field]),
                generated: Option.map(Option.fromUndefinedOr(generated?.[field]), (rule) =>
                    'where' in rule ? Column.Generated.Where({ where: conditions(rule.where) }) : Column.Generated.Path({ from: rename(rule.from), path: rule.path, jsonPath: ['$', ...rule.path.map((segment) => Formatter.formatJson(segment))].join('.') }),
                ),
                renamedFrom: Option.map(Option.fromUndefinedOr(previousNames?.[field]), rename),
                generation: Array.countBy(retiredColumns, Equal.equals(name)),
                retype: retype.includes(field),
            });
        });
        const foreignKeys = references.map(({ columns: from, table, onDelete = 'NO ACTION' }) => ({ columns: Array.map(from, rename), target: rename(table.name), key: Array.map(table.key, rename), onDelete }));
        const declaredIndexes = indexes.map(({ columns: parts, unique = false, include = [], where = {}, method = 'btree' }) => {
            const keys = Array.map(parts, (part) => (Predicate.isString(part) ? { column: rename(part), casefold: false } : { column: rename(part.casefold), casefold: true }));
            return { keys, unique, include: include.map(rename), where: conditions(where), method, parts: [...keys.map(Struct.get('column')), ...(method === 'btree' ? [] : [method])] };
        });
        const ordered = [key, ...declaredIndexes.filter(({ method }) => method === 'btree').map(({ keys }) => Array.takeWhile(keys, ({ casefold }) => !casefold).map(Struct.get('column')))];
        const unindexed = foreignKeys.filter(({ columns: from }) => !ordered.some((order) => Equal.equals(Array.take(order, from.length), from)));
        return new TableDefinition({
            name: rename(this.name),
            renamedFrom: Option.map(Option.fromUndefinedOr(renamedFrom), rename),
            key,
            columns: Record.values(columns),
            indexes: [...declaredIndexes, ...unindexed.map(({ columns: parts }) => ({ keys: Array.map(parts, (column) => ({ column, casefold: false })), unique: false, include: [], where: [], method: 'btree' as const, parts }))],
            references: foreignKeys,
            fulltext: Option.map(Option.fromUndefinedOr(fulltext), (search) => ({ ...search, columns: Array.map(search.columns, (field) => columns[field]) })),
            withoutRowid,
            tenant: Option.map(Option.fromUndefinedOr(tenant), ({ column, setting }) => ({ column: columns[column], setting })),
            mergeTree: { ttl: Option.map(Option.fromUndefinedOr(ttl), ({ column, after }) => ({ column: rename(column), after: Duration.fromInputUnsafe(after) })), version: Option.map(Option.fromUndefinedOr(version), rename), codecs: Record.mapKeys(Record.filter(codecs, Predicate.isNotUndefined), rename) },
            retired: { columns: retiredColumns, indexes: retiredIndexes.map((parts) => parts.map(rename)) },
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCount = Schema.decodeUnknownEffect(Schema.Tuple([Schema.Struct({ count: Schema.Union([Schema.Int, Schema.FiniteFromString]) })]));
const compileQueries = <F extends Fields>(
    schema: Schema.Struct<F>,
    definition: TableDefinition,
    { defaults = {}, previousSchemas = {}, unreadable = 'fail' }: { readonly defaults?: Record.ReadonlyRecord<string, unknown>; readonly previousSchemas?: Record.ReadonlyRecord<string, readonly Schema.Decoder<unknown>[] | undefined>; readonly unreadable?: TableOptions['unreadable'] },
) => {
    const { name: table, key, columns } = definition;
    const statements = new WeakMap<SqlClient.SqlClient, ReturnType<typeof tableStatements>>();
    const run = <A, E, R>(use: (queries: ReturnType<typeof tableStatements>) => Effect.Effect<A, E, R>) => Effect.flatMap(Effect.all([SqlDialect, SqlClient.SqlClient]), ([{ rows }, sql]) => use(statements.getOrInsertComputed(sql, () => tableStatements(definition, sql, rows))));
    const wireOf = ({ kind }: Column) => (kind === 'blob' ? Schema.NullOr(Schema.Uint8ArrayFromHex) : Schema.NullOr(Scalar));
    const storedCodecs = Record.fromIterableWith(columns, (column) => [column.name, wireOf(column)]);
    const wires = Record.fromIterableWith(columns, (column) => [column.name, Schema.encodeTo(wireOf(column))(column.schema)]);
    const writable = columns.filter(({ generated }) => Option.isNone(generated)).map(Struct.get('name'));
    const writableWires = Struct.pick(wires, writable);
    const pickKey = Struct.pick<Record.ReadonlyRecord<string, unknown>, readonly string[]>(key);
    const defaultRow = Record.getSomes(Record.map(defaults, (encoded, field) => Option.flatMap(definition.column(field), (column) => Schema.decodeUnknownOption(column.schema)(encoded))));
    const withDefaults = <Row extends object>(rows: Array.NonEmptyReadonlyArray<Row>) => Array.map(rows, (row) => ({ ...defaultRow, ...row }));

    const Batch = Schema.Array(Schema.Struct(writableWires));
    const Selected = Schema.Struct(
        Record.map(wires, (wire) => {
            const list = wire.pipe(Schema.NonEmptyArray, Schema.fromJsonString);
            const listed = Schema.Union([list, list.pipe(Schema.decodeTo(Schema.toType(wire), { decode: SchemaGetter.transform(Array.headNonEmpty), encode: SchemaGetter.transform(Array.of) }))]);
            const bound = Schema.optionalKey(Schema.encodeTo(Scalar)(wire));
            const compared = Schema.Struct({ not: Schema.optionalKey(listed), gt: bound, gte: bound, lt: bound, lte: bound, between: Schema.optionalKey(Schema.Tuple([bound.schema, bound.schema])) }).check(Schema.isMinProperties(1));
            return Schema.optionalKey(Schema.Union([listed, compared]));
        }),
    );
    const Request = Schema.Struct({ where: Selected, order: Schema.optional(Schema.Array(Schema.Union([Schema.String, Schema.Struct({ descending: Schema.String })]))), limit: Schema.optional(Schema.Natural), offset: Schema.optional(Schema.Natural), per: Schema.optional(Schema.String) });

    const documents = Record.filter(previousSchemas, Predicate.isNotUndefined);
    const documentNames = Record.keys(documents);
    const previousColumn = (name: string) => `#${name}`;
    const decodeDocuments = Schema.decodeUnknownEffect(Schema.Struct(Record.map(documents, (previous, field) => Schema.Union([...Option.toArray(Option.map(definition.column(field), Struct.get('schema'))), ...previous]))));
    const encodeDocuments = Schema.encodeUnknownEffect(Schema.Struct(Struct.pick<Fields, readonly string[]>(schema.fields, documentNames)));
    const encodeKeys = Schema.encodeUnknownEffect(Schema.fromJsonString(Schema.Array(Schema.Struct(Struct.pick(storedCodecs, key)))));
    const encodeUpgraded = Schema.encodeUnknownEffect(Schema.fromJsonString(Schema.Array(Schema.Struct({ ...Struct.pick(storedCodecs, [...key, ...documentNames]), ...Record.mapKeys(Struct.pick(storedCodecs, documentNames), previousColumn) }))));
    const decodeRow = Schema.decodeUnknownEffect(schema);
    const decodeRows = Schema.decodeUnknownEffect(Schema.mutable(Schema.Array(schema)));
    const load = Effect.fnUntraced(
        function* (row: SqlConnection.Row) {
            const current = yield* Effect.flatMap(decodeDocuments(row), encodeDocuments);
            return { row: yield* decodeRow({ ...row, ...current }), upgraded: [{ ...row, ...current, ...Record.mapKeys(row, previousColumn) }] };
        },
        (upgrading, row) =>
            decodeRow(row).pipe(
                Effect.map((current) => ({ row: current, upgraded: [] })),
                Effect.catch(() => upgrading),
                Effect.mapError((failure) => ({ row, failure })),
            ),
    );
    const read = (rows: readonly SqlConnection.Row[]) =>
        decodeRows(rows).pipe(
            Effect.map((current) => ({ rows: current, upgraded: [], unreadableRows: [] })),
            Effect.catch(
                Effect.fnUntraced(function* () {
                    const [loaded, failures] = yield* Effect.partition(rows, (row) => load(row));
                    yield* Effect.forEach(failures, ({ row, failure }) => (unreadable === 'fail' ? Effect.fail(failure) : Effect.annotateLogs(Effect.logInfo('row matches no declared schema', Cause.fail(failure)), { table, ...pickKey(row) })), { discard: true });
                    return { rows: loaded.map(Struct.get('row')), upgraded: loaded.flatMap(Struct.get('upgraded')), unreadableRows: failures.map(Struct.get('row')) };
                }),
            ),
        );
    const repair = ({ upgraded, unreadableRows }: Effect.Success<ReturnType<typeof read>>) =>
        Effect.all(
            [
                ...(Array.isReadonlyArrayNonEmpty(upgraded) ? [Effect.flatMap(encodeUpgraded(upgraded), (body) => run((queries) => queries.replace(documentNames, previousColumn, body)))] : []),
                ...(unreadable === 'delete' && Array.isReadonlyArrayNonEmpty(unreadableRows) ? [Effect.flatMap(encodeKeys(unreadableRows), (body) => run((queries) => queries.deleteUnreadable(body)))] : []),
            ],
            { discard: true },
        ).pipe(Effect.catchTag('SqlError', (error) => Effect.annotateLogs(Effect.logDebug('rows kept as they were stored', Cause.fail(error)), { table })));
    const write = SqlSchema.findAll({
        Request: Schema.Struct({ rows: Schema.fromJsonString(Batch.check(Schema.makeFilter((rows) => HashSet.size(HashSet.fromIterable(rows.map(pickKey))) === rows.length, { expected: 'rows with distinct keys' }))), keep: Schema.Array(Schema.String) }),
        Result: Schema.Struct({ key: Schema.Struct(Struct.pick<Fields, readonly string[]>(schema.fields, key)), inserted: Schema.BooleanFromBit }),
        execute: ({ rows, keep }) => run((queries) => queries.upsert(rows, Array.difference(writable, [...key, ...keep]))),
    });
    const compileStatement = <Req extends Schema.Constraint>(Requested: Req, build: (queries: ReturnType<typeof tableStatements>, request: Req['Encoded']) => Statement.Statement<SqlConnection.Row>) =>
        Function.flow(
            Schema.encodeEffect(Requested),
            Effect.flatMap((request) => run((queries) => Effect.succeed(build(queries, request)))),
        );
    const statement = {
        select: compileStatement(Request, (queries, request) => queries.select(request)),
        count: compileStatement(Selected, (queries, where) => queries.count(where)),
        exists: compileStatement(Selected, (queries, where) => queries.exists(where)),
        insert: Function.flow(
            withDefaults,
            compileStatement(Batch, (queries, rows) => queries.insertion(rows)),
        ),
        update: Function.flow(
            compileStatement(Schema.Struct({ where: Selected, patch: Schema.Struct(Record.map(writableWires, Schema.optionalKey)).check(Schema.isMinProperties(1)) }), (queries, { where, patch }) => queries.update(where, patch)),
            Effect.tap(() => SqlDialect.withCapabilities<'writes'>()),
        ),
        delete: Function.flow(
            compileStatement(Selected, (queries, where) => queries.delete(where)),
            Effect.tap(() => SqlDialect.withCapabilities<'writes'>()),
        ),
    };
    return {
        statement,
        tenant: definition.tenant,
        insert: Function.flow(withDefaults, SqlSchema.findNonEmpty({ Request: Batch, Result: schema, execute: (rows) => run((queries) => queries.insert(rows)) }), Effect.catchTag('NoSuchElementError', Effect.die)),
        ensure: Function.flow(withDefaults, SqlSchema.findNonEmpty({ Request: Schema.fromJsonString(Batch), Result: schema, execute: (body) => run((queries) => queries.ensure(body)) }), Effect.catchTag('NoSuchElementError', Effect.die)),
        upsert: <Row extends object>(rows: Array.NonEmptyReadonlyArray<Row>, keep: readonly string[]) => {
            const rowsWithDefaults = withDefaults(rows);
            const byKey = HashMap.fromIterable(rowsWithDefaults.map((row) => [pickKey(row), row] as const));
            return Effect.map(
                write({ rows: rowsWithDefaults, keep }),
                Array.map(({ key: rowKey, inserted }) => ({ row: HashMap.getUnsafe(byKey, rowKey), inserted })),
            );
        },
        update: Function.flow(statement.update, Effect.flatten, Effect.flatMap(read), Effect.map(Struct.get('rows'))),
        delete: Function.flow(statement.delete, Effect.flatten, Effect.flatMap(read), Effect.map(Struct.get('rows'))),
        select: Function.flow(statement.select, Effect.flatten, Effect.flatMap(read), Effect.tap(repair), Effect.map(Struct.get('rows'))),
        stream: Function.flow(
            Schema.encodeEffect(Request),
            Effect.flatMap((request) => run((queries) => Effect.succeed(queries.stream(request)))),
            Stream.unwrap,
            Stream.chunks,
            Stream.mapEffect(read),
            Stream.flatMap(({ rows }) => Stream.fromIterable(rows)),
        ),
        count: Function.flow(
            statement.count,
            Effect.flatten,
            Effect.flatMap(decodeCount),
            Effect.map(([{ count }]) => count),
        ),
        exists: Function.flow(statement.exists, Effect.flatten, Effect.map(Array.isReadonlyArrayNonEmpty)),
        resolver: SqlResolver.findById({ Id: Schema.Struct(Struct.pick(wires, key)), Result: Schema.toType(schema), ResultId: pickKey, execute: (keys) => run((queries) => queries.find(Formatter.formatJson(keys))).pipe(Effect.flatMap(read), Effect.tap(repair), Effect.map(Struct.get('rows'))) }).pipe((byId) =>
            RequestResolver.grouped(byId, (entry) => [Context.get(entry.context, SqlClient.SqlClient), byId.batchKey(entry)]),
        ),
        search: SqlSchema.findAll({
            Request: Schema.Struct({ text: Schema.String, limit: Schema.Natural, where: Schema.optionalKey(Selected), marks: Schema.optionalKey(Schema.Struct({ open: Schema.String, close: Schema.String })) }),
            Result: Schema.Struct({ row: schema, rank: Schema.Finite, highlight: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.fromJsonString, Schema.OptionFromNullOr) }),
            execute: (request) => run((queries) => queries.search(request)),
        }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Table };
