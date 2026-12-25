import { Array, Context, Effect, Equal, Filter, Formatter, Function, Graph, HashSet, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { SqlClient, SqlSchema, type Statement } from 'effect/sql';
import { type ColumnConstraint, type ForeignKeyTableConstraint, parseStmt, type Span, tokenize, tokenName, traverse } from 'sqlite3-parser';
import type { Database } from '#/database';
import type { Column } from '#/schema/column';
import { ObjectIdentity } from '#/schema/object-identity';
import { Reconciliation } from '#/schema/reconciliation';
import { Table } from '#/schema/table';
import { SqlDialect } from '#/sql-dialect';

// --- [VALUES] --------------------------------------------------------------------------

const columnTypes = { text: 'TEXT', uuid: 'TEXT', json: 'TEXT', instant: 'TEXT', integer: 'INTEGER', decimal: 'TEXT', real: 'REAL', boolean: 'INTEGER', blob: 'BLOB' } as const satisfies Record.ReadonlyRecord<Column['kind'], string>;
const rowidAliases: ReadonlySet<string> = new Set(['rowid', 'oid', '_rowid_']);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [QUERIES]

const readStorage = SqlSchema.findOneOption({ Request: Schema.Void, Result: Schema.Struct({ stale: Schema.BooleanFromBit }), execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT auto_vacuum <> 2 AS stale FROM pragma_auto_vacuum, pragma_database_list WHERE name = 'main' AND file <> ''`) });
const observeSchema = SqlSchema.findOne({
    Request: Schema.Array(Schema.String),
    Result: Schema.Struct({
        observed: Schema.fromJsonString(
            Schema.Struct({
                tables: Schema.Array(
                    Schema.Struct({
                        name: Schema.String,
                        strict: Schema.BooleanFromBit,
                        withoutRowid: Schema.BooleanFromBit,
                        sql: Schema.String,
                        columns: Schema.Array(Schema.Struct({ name: Schema.String, type: Schema.OptionFromNullOr(Schema.String), required: Schema.BooleanFromBit, default: Schema.OptionFromNullOr(Schema.String), hidden: Schema.Int })),
                        references: Schema.Array(Schema.Struct({ target: Schema.String, onDelete: Table.ReferentialAction, onUpdate: Table.ReferentialAction, columns: Schema.NonEmptyArray(Schema.String), to: Schema.Array(Schema.String) })),
                        indexes: Schema.Array(Schema.Struct({ name: Schema.String, sql: Schema.String, unique: Schema.BooleanFromBit, partial: Schema.BooleanFromBit, keys: Schema.Array(Schema.Struct({ name: Schema.OptionFromNullOr(Schema.String), collation: Schema.String, descending: Schema.BooleanFromBit })) })),
                        triggers: Schema.Array(Schema.Struct({ name: Schema.String, sql: Schema.String })),
                    }),
                ),
                virtual: Schema.Record(Schema.String, Schema.String),
            }),
        ),
    }),
    execute: (reserved) =>
        SqlClient.SqlClient.use(
            (sql) => sql`WITH relations AS (SELECT l.name, l.type, l.strict, l.wr, m.sql FROM pragma_table_list l JOIN sqlite_schema m ON m.name = l.name AND m.type = 'table' WHERE l.schema = 'main' AND ${sql.and(['sqlite_*', ...reserved].map((pattern) => sql`l.name NOT GLOB ${pattern}`))})
                SELECT json_object(
                    'tables', json((SELECT json_group_array(json_object('name', r.name, 'strict', r.strict, 'withoutRowid', r.wr, 'sql', r.sql,
                        'columns', json((SELECT json_group_array(json_object('name', x.name, 'type', nullif(x.type, ''), 'required', x."notnull", 'default', x.dflt_value, 'hidden', x.hidden)) FROM pragma_table_xinfo(r.name) x)),
                        'references', json((SELECT json_group_array(json_object('target', f."table", 'onDelete', f.on_delete, 'onUpdate', f.on_update,
                            'columns', json((SELECT json_group_array(k."from" ORDER BY k.seq) FROM pragma_foreign_key_list(r.name) k WHERE k.id = f.id)),
                            'to', json((SELECT json_group_array(k."to" ORDER BY k.seq) FROM pragma_foreign_key_list(r.name) k WHERE k.id = f.id AND k."to" IS NOT NULL)))) FROM pragma_foreign_key_list(r.name) f WHERE f.seq = 0)),
                        'indexes', json((SELECT json_group_array(json_object('name', i.name, 'sql', m.sql, 'unique', i."unique", 'partial', i.partial,
                            'keys', json((SELECT json_group_array(json_object('name', k.name, 'collation', k.coll, 'descending', k."desc")) FROM pragma_index_xinfo(i.name) k WHERE k."key" = 1)))) FROM pragma_index_list(r.name) i JOIN sqlite_schema m ON m.name = i.name AND m.type = 'index' WHERE i.origin = 'c')),
                        'triggers', json((SELECT json_group_array(json_object('name', m.name, 'sql', m.sql)) FROM sqlite_schema m WHERE m.type = 'trigger' AND m.tbl_name = r.name)))) FROM relations r WHERE r.type = 'table')),
                    'virtual', json((SELECT json_group_object(r.name, r.sql) FROM relations r WHERE r.type = 'virtual'))
                ) AS observed`,
        ),
});

// --- [INSPECTION]

const unpreservedForeignKey = ({ clause, deferClause }: Pick<ForeignKeyTableConstraint, 'clause' | 'deferClause'>) => deferClause !== undefined || clause.args.some(({ type }) => type === 'MatchRefArg');
const unpreservedColumnConstraint = Match.type<ColumnConstraint>().pipe(
    Match.discriminator('type')('DefaultColumnConstraint', 'GeneratedColumnConstraint', Function.constFalse),
    Match.discriminator('type')('PrimaryKeyColumnConstraint', 'UniqueColumnConstraint', 'CheckColumnConstraint', 'CollateColumnConstraint', 'DeferColumnConstraint', Function.constTrue),
    Match.discriminatorsExhaustive('type')({ NotNullColumnConstraint: ({ conflictClause }) => conflictClause !== undefined, ForeignKeyColumnConstraint: unpreservedForeignKey }),
);

// --- [DDL]

const searchName = (table: string) => `${table}_fts`;
const decodeHighlights = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.NullOr(Schema.String))));
const inlineComment = ((sql, _, identity) => ({ inline: sql.literal(` /* ${Formatter.formatJson(identity).replaceAll('*/', String.raw`*\/`)} */`) }) as const) satisfies SqlDialect['Service']['ddl']['comment'];
const domainChecks: Partial<Record.ReadonlyRecord<Column['kind'], (sql: SqlClient.SqlClient, subject: Statement.Fragment) => Statement.Fragment>> = { boolean: (sql, subject) => sql`${subject} IN (0, 1)`, json: (sql, subject) => sql`json_valid(${subject})` };
const plainDdl: SqlDialect['Service']['ddl'] = {
    type: ({ kind }) => columnTypes[kind],
    constant: ({ kind }, value) =>
        Match.value(columnTypes[kind]).pipe(
            Match.whenOr('INTEGER', 'REAL', () => `${value}`),
            Match.orElse(() => Reconciliation.literal(`${value}`)),
        ),
    codePoints: (sql, subject) => sql`length(${subject})`,
    cased: (sql, subject, casing) => sql`${sql.literal(casing)}(${subject}) = ${subject}`,
    domain: (sql, subject, kind) => Array.fromNullishOr(domainChecks[kind]?.(sql, subject)),
    generatedExpression: (sql, { kind }, { from, jsonPath }) => sql.join(' ', false)([sql`${sql(from)}`, kind === 'json' ? '->' : '->>', Reconciliation.literal(jsonPath)]),
    generatedClause: (sql, expression) => sql`AS (${expression}) VIRTUAL`,
    constraint: (_, __, text) => text,
    comment: inlineComment,
    methods: ['btree'],
    casefold: (sql, name) => sql`${sql(name)} COLLATE NOCASE`,
    covering: (sql, { unique, include }) => ({ keys: unique ? [] : include.map((name) => sql`${sql(name)}`), clause: [] }),
    suffix: (sql, { withoutRowid }) => sql.literal(withoutRowid ? ' STRICT, WITHOUT ROWID' : ' STRICT'),
    rename: (sql, from, to) => sql`ALTER TABLE ${sql(from)} RENAME TO ${to}`,
    refusals: ({ columns, indexes }) => {
        const all = Record.values(columns);
        const folded = new Set(indexes.flatMap(({ keys }) => keys.filter(Struct.get('casefold')).map(Struct.get('column'))));
        return [
            { option: 'fields', columns: all.filter(({ name }) => rowidAliases.has(name.toLowerCase())).map(Struct.get('name')), detail: 'take a name of the row id' },
            { option: 'indexes', columns: all.filter(({ name, ascii }) => !ascii && folded.has(name)).map(Struct.get('name')), detail: 'fold case which SQLite does for ASCII text alone' },
        ];
    },
};
const fulltextDdl: SqlDialect['Service']['ddl'] = {
    ...plainDdl,
    fulltext: (sql, tableName, { columns, tokenizer }) => {
        const name = searchName(tableName);
        const virtual = sql(name);
        const table = sql(tableName);
        const values = sql.csv(columns.map((entry) => sql`${sql(entry.name)}`));
        const row = (prefix: string) => sql.csv(columns.map((entry) => sql`${sql.literal(prefix)}.${sql(entry.name)}`));
        const inserted = sql`INSERT INTO ${virtual} ("rowid", ${values}) VALUES (NEW."rowid", ${row('NEW')});`;
        const deleted = sql`INSERT INTO ${virtual} (${virtual}, "rowid", ${values}) VALUES ('delete', OLD."rowid", ${row('OLD')});`;
        const spec = Table.Tokenizer.$match(tokenizer, { Trigram: () => 'trigram', Words: ({ tokenize: configured }) => configured });
        return {
            indexes: [],
            virtual: Option.some({
                name,
                create: sql`CREATE VIRTUAL TABLE ${virtual} USING fts5 (${values}, content = ${sql.literal(Reconciliation.literal(tableName))}, content_rowid = 'rowid', tokenize = ${sql.literal(Reconciliation.literal(spec))})`,
                triggers: Record.collect({ insert: inserted, delete: deleted, update: sql`${deleted} ${inserted}` }, (event, body) => {
                    const triggerName = `${name}_${event}`;
                    return { name: triggerName, create: sql`CREATE TRIGGER ${sql(triggerName)} AFTER ${sql.literal(event.toUpperCase())} ON ${table} BEGIN ${body} END` };
                }),
                rebuild: sql`INSERT INTO ${virtual} (${virtual}) VALUES ('rebuild')`,
            }),
        };
    },
    refusals: (table) => [
        ...plainDdl.refusals(table),
        { option: 'fulltext', columns: Option.isNone(table.fulltext) || (!table.withoutRowid && Record.some(table.columns, ({ name, kind }) => kind === 'integer' && Equal.equals(table.key, [name]))) ? [] : table.key, detail: 'needs one integer key and a row id to index by' },
    ],
};

// --- [ROWS]

const rows: Omit<SqlDialect['Service']['rows'], 'streaming'> = {
    element: (sql, { kind }, text) => (kind === 'blob' ? sql`unhex(${text})` : text),
    read: (sql, { name, stringEncoded }, scope) => (stringEncoded ? sql`CAST(${scope}${sql(name)} AS TEXT) AS ${sql(name)}` : sql`${scope}${sql(name)}`),
    valueSource: (sql, body) => sql`json_each(${body}) e`,
    rowSource: (sql, body) => sql`${rows.valueSource(sql, body)} WHERE true`,
    field: (sql, entry) => rows.element(sql, entry, sql`e.value ->> ${sql.literal(Reconciliation.literal(`$.${Formatter.formatJson(entry.name)}`))}`),
    insert: ({ sql, insertInto, projection }, body) => insertInto(body, sql`RETURNING ${projection()}`),
};
const writes: Omit<NonNullable<SqlDialect['Service']['writes']>, 'batched'> = {
    upsert: ({ sql, prefix, aliases, keys, returnedKey, onConflictDoNothing, insertInto }, body, set) => {
        const returning = (inserted: 0 | 1) => sql`RETURNING ${returnedKey}, ${sql.literal(`${inserted}`)} AS ${aliases.inserted}`;
        const inserted = insertInto(body, onConflictDoNothing, returning(1));
        return Array.match(set, {
            onEmpty: () => Array.of(inserted),
            onNonEmpty: (updatable) => {
                const listed = (scope: Statement.Fragment) => sql.csv(updatable.map(({ name }) => sql`${scope}${sql(name)}`));
                const offered = listed(sql.literal('excluded.'));
                return [inserted, insertInto(body, sql`ON CONFLICT (${keys()}) DO UPDATE SET (${listed(sql.literal(''))}) = (${offered}) WHERE (${listed(prefix)}) IS DISTINCT FROM (${offered})`, returning(0))];
            },
        });
    },
    ensure: ({ sql, table, prefix, keys, projection, offeredKey, onConflictDoNothing, insertInto }, body) => [insertInto(body, onConflictDoNothing), sql`SELECT ${projection()} FROM ${table} WHERE (${keys()}) IN (SELECT ${offeredKey} FROM ${rows.valueSource(sql, body)}) ORDER BY ${keys(prefix)}`],
};
const search: NonNullable<SqlDialect['Service']['search']> = ({ sql, name, table, prefix, keys, projection, aliases }, { fulltext: { columns, tokenizer }, text, pattern, marks, limit }) => {
    const virtual = sql(searchName(name));
    const { filter, rank, order, mark, unmarked } =
        Table.Tokenizer.$is('Trigram')(tokenizer) && Iterator.from(text).drop(2).next().done === true
            ? { filter: sql.or(columns.map((entry) => sql`${virtual}.${sql(entry.name)} LIKE ${pattern} ESCAPE '\\'`)), rank: sql.literal('0'), order: keys(prefix), mark: (column: string) => sql`${virtual}.${sql(column)}`, unmarked: marks }
            : {
                  filter: sql`${virtual} MATCH ${Table.Tokenizer.$match(tokenizer, { Trigram: () => [text], Words: () => text.trim().split(/\s+/v) })
                      .map((term) => `"${term.replaceAll('"', '""')}"`)
                      .join(' ')}`,
                  rank: sql`-${virtual}."rank"`,
                  order: sql`${virtual}."rank", ${keys(prefix)}`,
                  mark: (_: string, index: number, { open, close }: Option.Option.Value<typeof marks>) => sql`highlight(${virtual}, ${sql.literal(index.toString())}, ${open}, ${close})`,
                  unmarked: Option.none(),
              };
    const marked = Option.match(marks, { onNone: () => sql.literal('NULL'), onSome: (pair) => sql`json_object(${sql.csv(columns.flatMap((entry, index) => [Reconciliation.literal(entry.name), mark(entry.name, index, pair)]))})` });
    const statement = sql`SELECT ${projection(prefix)}, ${rank} AS ${aliases.rank}, ${marked} AS ${aliases.highlight} FROM ${virtual} JOIN ${table} ON ${table}."rowid" = ${virtual}."rowid" WHERE ${filter} ORDER BY ${order} LIMIT ${limit}`;
    return Option.match(unmarked, {
        onNone: () => statement,
        onSome: ({ open, close }) => {
            const alias = aliases.highlight.value;
            const matcher = new RegExp(RegExp.escape(text), 'giu');
            return Effect.map(
                statement,
                Array.map((row) => Option.match(decodeHighlights(row[alias]), { onNone: () => row, onSome: (decoded) => ({ ...row, [alias]: Formatter.formatJson(Record.map(decoded, (value) => value?.replaceAll(matcher, (found) => `${open}${found}${close}`) ?? null)) }) })),
            );
        },
    });
};

// --- [DIALECT]

const sqliteDialect = <const Fulltext extends boolean = true>(
    { config: { transformQueryNames = Function.identity, filename, readonly, readwrite } }: { readonly config: { readonly transformQueryNames?: ((name: string) => string) | undefined; readonly filename?: string; readonly readonly?: boolean | undefined; readonly readwrite?: boolean | undefined } },
    { reserved = [], streaming = false, transactional = true, batched = false, fulltext }: { readonly reserved?: readonly string[] | undefined; readonly streaming?: boolean | undefined; readonly transactional?: boolean | undefined; readonly batched?: boolean | undefined; readonly fulltext?: Fulltext | undefined } = {},
): Effect.Effect<Context.Context<SqlDialect<'writes' | (true extends Fulltext ? 'search' : never)>>> => {
    const ddl = fulltext === false ? plainDdl : fulltextDdl;
    const writable = filename !== undefined && readonly !== true && readwrite !== false && !/^\s*file:.*[&?](?:mode=ro|immutable=(?:[1-9]|on|true|yes))/iv.test(filename);
    return Effect.succeed(
        Context.make(SqlDialect.withCapabilities<'writes' | 'search'>(), {
            transformQueryNames,
            transactional,
            ddl,
            rows: { ...rows, streaming },
            writes: { ...writes, batched },
            search,
            open: (sql) =>
                (writable ? readStorage(undefined) : Effect.succeedNone).pipe(
                    Effect.provideService(SqlClient.SqlClient, sql),
                    Effect.catchTag('SchemaError', Effect.die),
                    Effect.flatMap(
                        Option.match({
                            onNone: () => Effect.void,
                            onSome: ({ stale }) => sql`PRAGMA auto_vacuum = INCREMENTAL`.pipe(Effect.andThen(sql`VACUUM`), Effect.when(Effect.succeed(stale)), Effect.andThen(sql`PRAGMA incremental_vacuum`), Effect.andThen(sql`PRAGMA synchronous = NORMAL`), Effect.andThen(sql`PRAGMA optimize = 0x10002`)),
                        }),
                    ),
                ),
            plan: Effect.fnUntraced(function* (sql: SqlClient.SqlClient, database: Database) {
                const [{ observed }, compiled] = yield* Effect.all([observeSchema(reserved).pipe(Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die), Effect.provideService(SqlClient.SqlClient, sql)), Reconciliation.compile(sql, ddl, database)], { concurrency: 'unbounded' });
                const resolved = compiled.diff(
                    observed.tables.map(({ columns, ...table }) =>
                        Match.value(parseStmt(table.sql)).pipe(
                            Match.when({ status: 'ok', root: { type: 'CreateTableStmt', body: { type: 'ColumnsAndConstraintsCreateTableBody' } } }, ({ root: { tblName, body } }) => {
                                const [, anchored] = Array.mapAccum(tokenize(table.sql, { emitTrivia: true }), -1, (anchor, { type, text, span }) =>
                                    Match.value(tokenName(type)).pipe(
                                        Match.whenOr('SPACE', 'COMMENT', () => [anchor, text.startsWith('/*') ? Option.all([Option.some(anchor), ObjectIdentity.decode(text.slice(2, -2).trim())]) : Option.none()] as const),
                                        Match.orElse(() => [span.offset + span.length, Option.none()] as const),
                                    ),
                                );
                                const identities = new Map(Array.getSomes(anchored));
                                const identityAt = ({ offset, length }: Span) => Option.fromUndefinedOr(identities.get(offset + length));
                                const columnIdentities = new Map(body.columns.map(({ colName }) => [colName.text.toLowerCase(), identityAt(colName.span)]));
                                const constrained = new Set(body.columns.filter(({ constraints }) => constraints.some(({ constraint }) => unpreservedColumnConstraint(constraint))).map(({ colName }) => colName.text.toLowerCase()));
                                traverse(body, {
                                    keys: { ColumnsAndConstraintsCreateTableBody: ['constraints'], ForeignKeyTableConstraint: ['columns'], FunctionCallExpr: ['args', 'orderBy', 'filterOver'], FunctionCallStarExpr: ['filterOver'] },
                                    nodes: {
                                        ForeignKeyTableConstraint: (constraint) => (unpreservedForeignKey(constraint) ? 'continue' : 'skip'),
                                        IndexedColumn: ({ colName }) => {
                                            constrained.add(colName.text.toLowerCase());
                                        },
                                        Id: ({ name }) => {
                                            constrained.add(name.toLowerCase());
                                        },
                                        QualifiedExpr: ({ column }) => {
                                            constrained.add(column.text.toLowerCase());
                                        },
                                    },
                                });
                                return {
                                    ...table,
                                    autoincrement: [...body.columns, body].some(({ constraints = [] }) => constraints.some(({ constraint }) => 'autoIncrement' in constraint && constraint.autoIncrement)),
                                    identity: identityAt(tblName.objName.span),
                                    columns: columns.map((column) => {
                                        const normalized = column.name.toLowerCase();
                                        return { ...column, identity: columnIdentities.get(normalized) ?? Option.none(), constrained: constrained.has(normalized) };
                                    }),
                                };
                            }),
                            Match.orElse(() => ({ ...table, autoincrement: false, identity: Option.none(), columns: columns.map((column) => ({ ...column, identity: Option.none(), constrained: false })) })),
                        ),
                    ),
                );
                const populated = new Set(yield* resolved.populated);
                const quoted = (name: string) => sql`${sql(name)}`;
                const tables = resolved.matched.map((entry) => {
                    const dropping = new Set(entry.dropping.map(Struct.get('name')));
                    const present = new Set([...entry.fields.map(({ definition }) => definition.column.name), ...entry.retained.map(Struct.get('name'))]);
                    const foreignKeys = entry.live.references.map((reference) => {
                        const parent = resolved.resolveTarget(reference.target);
                        return { ...reference, target: parent.name, columns: Array.map(reference.columns, entry.renamed), to: reference.to.map(parent.renamed) };
                    });
                    const [synced, triggers] = Array.partition(
                        entry.live.triggers,
                        Filter.fromPredicate(({ name }) => [entry.live.name, entry.declared.name].some((owner) => name.startsWith(`${searchName(owner)}_`))),
                    );
                    const declaredReferenceColumns = HashSet.fromIterable(entry.foreignKeys.map(Struct.get('columns')));
                    const wantedIndexes = entry.indexes.map(({ name, parts, text, declared }) => ({
                        name,
                        previousName: entry.previousIdentifier(parts),
                        created: text([]),
                        shape: Option.map(declared, ({ keys, unique, include, where }) => ({
                            unique,
                            partial: Array.isReadonlyArrayNonEmpty(where),
                            keys: [...keys, ...(unique ? [] : include).map((column) => ({ column, casefold: false }))].map(({ column, casefold }) => ({ name: Option.some(column), collation: casefold ? 'NOCASE' : 'BINARY', descending: false })),
                        })),
                    }));
                    const declaredIndexes = new Map(wantedIndexes.map((index) => [index.name, index]));
                    const retiring = new Set([...entry.retiredIndexes, ...wantedIndexes.filter(({ name, previousName }) => previousName !== name).map(Struct.get('previousName'))]);
                    const [dropped, retained] = Array.partition(
                        entry.live.indexes,
                        Filter.fromPredicate(
                            ({ name, sql: definition, unique, partial, keys }) =>
                                retiring.has(name) ||
                                keys.some((key) => Option.exists(key.name, (column) => dropping.has(column))) ||
                                Option.exists(Option.fromUndefinedOr(declaredIndexes.get(name)), ({ shape, created }) => !Option.contains(shape, { unique, partial, keys: keys.map(Struct.evolve({ name: Option.map(entry.renamed) })) }) || (partial && definition !== created.compile(true)[0])),
                        ),
                    );
                    const retainedIndexNames = new Set(retained.map(Struct.get('name')));
                    const liveKeys = HashSet.fromIterable(foreignKeys.map(Struct.pick(['target', 'columns', 'onDelete'])));
                    const needsRebuild =
                        entry.owned &&
                        (!entry.live.strict ||
                            entry.live.withoutRowid !== entry.declared.withoutRowid ||
                            (Array.isReadonlyArrayNonEmpty(entry.required) && !populated.has(entry.live.name)) ||
                            entry.foreignKeys.some((link) => !HashSet.has(liveKeys, Struct.pick(link, ['target', 'columns', 'onDelete']))) ||
                            foreignKeys.some(({ columns }) => columns.some((name) => dropping.has(name))) ||
                            (entry.live.name !== entry.declared.name && Option.isNone(entry.live.identity)) ||
                            entry.fields.some(({ definition, found, recordedDigest }) =>
                                Option.exists(
                                    found,
                                    ({ name, type, required, default: stored, identity }) =>
                                        (name !== definition.column.name && Option.isNone(identity)) ||
                                        (Option.isNone(definition.column.generated) && Option.exists(recordedDigest, Predicate.not(Equal.equals(definition.digest)))) ||
                                        (definition.column.retype && (!Option.contains(type, definition.type) || required === definition.column.nullable || !Equal.equals(stored, definition.defaultSql) || !Option.contains(recordedDigest, definition.digest))),
                                ),
                            ));
                    return {
                        ...entry,
                        foreignKeys,
                        synced,
                        triggers,
                        undeclaredReferences: foreignKeys.filter(({ columns }) => columns.every((name) => present.has(name)) && !HashSet.has(declaredReferenceColumns, columns)),
                        needsRebuild,
                        dropped,
                        indexes: wantedIndexes.map(Struct.get('created')),
                        missing: wantedIndexes.filter(({ name }) => !retainedIndexNames.has(name)).map(Struct.get('created')),
                        undeclared: retained.filter((row) => !declaredIndexes.has(row.name)),
                    };
                });
                const positions = new Map(tables.map(({ declared }, index) => [declared.name, index]));
                const rebuildGraph = Graph.fromSnapshot({
                    type: 'directed',
                    nodes: tables.map((data, index) => ({ index, data })),
                    edges: tables.flatMap((entry, target) => entry.foreignKeys.flatMap(({ target: parent }) => Array.fromNullishOr(positions.get(parent)).map((source) => ({ source, target, data: undefined })))).map((edge, index) => ({ ...edge, index })),
                });
                const rebuiltSet = new Set(rebuildGraph.pipe(Graph.dfs({ start: Graph.findNodes(rebuildGraph, Struct.get('needsRebuild')) }), Graph.values));
                const [rebuilds, unbuilt] = Array.partition(tables, (entry) => {
                    const recreated = rebuiltSet.has(entry);
                    const searched = {
                        ...entry,
                        textIndex: Option.match(entry.virtual, {
                            onNone: () => ({ recreate: false, dropped: Array.empty<Statement.Statement<object>>(), created: Array.empty<Statement.Statement<object>>() }),
                            onSome: (virtual) => {
                                const recreate = observed.virtual[virtual.name] !== virtual.create.compile(true)[0];
                                const superseded = Array.dedupe([virtual.name, searchName(entry.live.name)]).filter((name) => Record.has(observed.virtual, name) && (recreate || name !== virtual.name));
                                const held = recreated ? [] : entry.synced;
                                const expected = new Map(virtual.triggers.map(({ name, create }) => [name, create.compile(true)[0]]));
                                const currentNames = new Set(held.filter((row) => expected.get(row.name) === row.sql).map(Struct.get('name')));
                                return {
                                    recreate,
                                    dropped: [...superseded.map((name) => sql`DROP TABLE ${sql(name)}`), ...held.filter(({ name }) => !currentNames.has(name)).map(({ name }) => sql`DROP TRIGGER ${sql(name)}`)],
                                    created: [...(recreate ? [virtual.create] : []), ...virtual.triggers.filter(({ name }) => !currentNames.has(name)).map(Struct.get('create')), ...(recreate ? [virtual.rebuild] : [])],
                                };
                            },
                        }),
                    };
                    return recreated ? Result.succeed(searched) : Result.fail(searched);
                });
                const stagingByName = new Map(rebuilds.map(({ declared, staging }) => [declared.name, staging]));
                const staged = (name: string) => quoted(stagingByName.get(name) ?? name);
                const rebuilding = rebuilds.map((entry) => {
                    const kept = entry.retained.filter(({ hidden }) => hidden === 0);
                    const copied = sql.csv(
                        [...(entry.live.withoutRowid || entry.declared.withoutRowid ? [] : ['rowid']), ...entry.fields.filter(({ definition, found }) => Option.isNone(definition.column.generated) && Option.isSome(found)).map(({ definition }) => definition.column.name), ...kept.map(Struct.get('name'))].map(quoted),
                    );
                    const liveColumns = sql.csv([...(entry.live.withoutRowid ? [] : ['rowid']), ...entry.live.columns.map(({ name }) => entry.renamed(name))].map(quoted));
                    const elements = [
                        ...kept.map(({ name, type, required, default: stored, identity }) => {
                            const inline = Option.match(identity, { onNone: () => sql.literal(''), onSome: (recorded) => inlineComment(sql, name, recorded).inline });
                            return sql.join(' ', false)([sql`${sql(name)}${inline}`, Option.getOrElse(type, () => 'ANY'), ...(required ? ['NOT NULL'] : []), ...Option.toArray(stored).map((value) => `DEFAULT ${value}`)]);
                        }),
                        ...entry.undeclaredReferences.map(({ columns, target, to, onDelete, onUpdate }) =>
                            sql.join(' ', false)(['FOREIGN KEY', sql`(${sql.csv(columns.map(quoted))})`, 'REFERENCES', staged(target), ...(Array.isReadonlyArrayNonEmpty(to) ? [sql`(${sql.csv(to.map(quoted))})`] : []), `ON UPDATE ${onUpdate} ON DELETE ${onDelete}`]),
                        ),
                    ];
                    return {
                        ...entry,
                        create: entry.create({ target: staged, elements, autoincrement: entry.live.autoincrement, claimed: entry }),
                        copy: sql`WITH live(${liveColumns}) AS (SELECT ${sql.literal(entry.live.withoutRowid ? '*' : '"rowid", *')} FROM ${entry.table}) INSERT INTO ${quoted(entry.staging)} (${copied}) SELECT ${copied} FROM live`,
                    };
                });
                const needsOptimize =
                    resolved.created.some(({ indexes, virtual }) => Array.isReadonlyArrayNonEmpty(indexes) || Option.isSome(virtual)) ||
                    unbuilt.some(({ missing, textIndex }) => Array.isReadonlyArrayNonEmpty(missing) || textIndex.recreate) ||
                    rebuilding.some(({ indexes, textIndex }) => Array.isReadonlyArrayNonEmpty(indexes) || textIndex.recreate);
                return yield* resolved.plan({
                    findings: rebuilds.map(({ declared, retained }) => ({ table: declared.name, option: 'retired' as const, columns: retained.filter(({ hidden, constrained }) => hidden !== 0 || constrained).map(Struct.get('name')), detail: 'misses undeclared columns whose constraint a rebuild drops' })),
                    replaced: rebuilds.map(({ live }) => live.name),
                    populated: tables.filter(({ owned, required, live }) => Array.isReadonlyArrayNonEmpty(required) && (!owned || populated.has(live.name))).map(({ live }) => live.name),
                    runConcurrent: Effect.void,
                    drifted: ({ live }, { definition, found }) => live.strict && Option.exists(found, ({ type, required, default: stored }) => !Option.contains(type, definition.type) || required === definition.column.nullable || !Equal.equals(stored, definition.defaultSql)),
                    preamble: [],
                    opening: Array.isReadonlyArrayNonEmpty(rebuilds) || Array.isReadonlyArrayNonEmpty(resolved.removed) ? [sql`PRAGMA defer_foreign_keys = on`] : [],
                    statements: [
                        ...resolved.removed
                            .map(searchName)
                            .filter((name) => Record.has(observed.virtual, name))
                            .map((name) => sql`DROP TABLE ${sql(name)}`),
                        ...resolved.created.flatMap(({ create, indexes, virtual }) => [create(), ...indexes.map(({ text }) => text([])), ...Option.toArray(virtual).flatMap((table) => [table.create, ...table.triggers.map(Struct.get('create'))])]),
                        ...unbuilt.flatMap((entry) => [
                            ...entry.dropped.map(({ name }) => sql`DROP INDEX ${sql(name)}`),
                            ...entry.textIndex.dropped,
                            ...entry.dropping.map(({ name }) => sql`ALTER TABLE ${entry.table} DROP COLUMN ${sql(name)}`),
                            ...entry.added.map(({ text }) => sql`ALTER TABLE ${entry.table} ADD COLUMN ${text}`),
                            ...entry.missing,
                            ...entry.textIndex.created,
                        ]),
                        ...rebuilding.map(Struct.get('create')),
                        ...Array.match(
                            rebuilding.filter(({ live }) => live.autoincrement),
                            { onEmpty: Array.empty, onNonEmpty: (counted) => [sql`INSERT INTO sqlite_sequence (name, seq) SELECT m.value, s.seq FROM sqlite_sequence s JOIN json_each(${Formatter.formatJson(Record.fromIterableWith(counted, ({ declared: { name }, staging }) => [name, staging]))}) m ON m.key = s.name`] },
                        ),
                        ...rebuilding.map(Struct.get('copy')),
                        ...rebuilding.map(({ table }) => sql`DROP TABLE ${table}`),
                        ...rebuilding.map(({ staging, table }) => sql`ALTER TABLE ${quoted(staging)} RENAME TO ${table}`),
                        ...rebuilding.flatMap((entry) => [...entry.indexes, ...[...entry.undeclared, ...entry.triggers].map(({ sql: definition }) => sql.unsafe(definition)), ...entry.textIndex.dropped, ...entry.textIndex.created]),
                        ...(needsOptimize ? [sql`PRAGMA optimize`] : []),
                    ],
                    concurrent: [],
                    undeclared: { indexes: tables.flatMap(({ undeclared }) => undeclared.map(Struct.get('name'))), references: tables.flatMap(({ declared, undeclaredReferences }) => undeclaredReferences.map(({ columns, target }) => ({ table: declared.name, columns, target }))) },
                });
            }),
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sqliteDialect };
