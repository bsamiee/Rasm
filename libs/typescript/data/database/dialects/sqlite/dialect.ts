import { Array, Context, Effect, Equal, Filter, Formatter, Function, Graph, HashSet, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { SqlClient, SqlSchema, type Statement } from 'effect/sql';
import { type ColumnConstraint, type ForeignKeyTableConstraint, parseStmt, type TableConstraint, tokenize, tokenName, traverse } from 'sqlite3-parser';
import type { Catalog } from '#/catalog';
import { Engine } from '#/engine';
import { ReconciliationError } from '#/errors';
import type { Column } from '#/schema/column';
import { Reconciliation } from '#/schema/reconciliation';
import { Table } from '#/schema/table';

// --- [CONSTANTS] -----------------------------------------------------------------------

const columnTypes = { text: 'TEXT', uuid: 'TEXT', json: 'TEXT', instant: 'TEXT', integer: 'INTEGER', decimal: 'TEXT', real: 'REAL', boolean: 'INTEGER', blob: 'BLOB' } as const satisfies Record.ReadonlyRecord<Column['kind'], string>;
const rowidAliases: ReadonlySet<string> = new Set(['rowid', 'oid', '_rowid_']);
const persistent = /^(?!:memory:$)./u;

// --- [MODELS] --------------------------------------------------------------------------

class ObservedTable extends Schema.Opaque<ObservedTable>()(
    Schema.Struct({
        name: Schema.String,
        strict: Schema.BooleanFromBit,
        withoutRowid: Schema.BooleanFromBit,
        sql: Schema.String,
        columns: Schema.Array(Schema.Struct({ name: Schema.String, type: Schema.OptionFromNullOr(Schema.String), required: Schema.BooleanFromBit, default: Schema.OptionFromNullOr(Schema.String), hidden: Schema.Int })),
        references: Schema.Array(Schema.Struct({ target: Schema.String, onDelete: Table.ReferentialAction, onUpdate: Table.ReferentialAction, columns: Schema.NonEmptyArray(Schema.String), to: Schema.Array(Schema.String) })),
        indexes: Schema.Array(Schema.Struct({ name: Schema.String, sql: Schema.String, unique: Schema.BooleanFromBit, partial: Schema.BooleanFromBit, keys: Schema.Array(Schema.Struct({ name: Schema.NullOr(Schema.String), collation: Schema.String, descending: Schema.BooleanFromBit })) })),
        triggers: Schema.Array(Schema.Struct({ name: Schema.String, sql: Schema.String })),
    }),
) {}
class ObservedSchema extends Schema.Opaque<ObservedSchema>()(
    Schema.Struct({
        tables: Schema.Array(ObservedTable),
        virtual: Schema.Array(Schema.Struct({ name: Schema.String, sql: Schema.String })),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [QUERIES]

const readAutoVacuum = SqlSchema.findOne({
    Request: Schema.Void,
    Result: Schema.Struct({ incremental: Schema.BooleanFromBit }),
    execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT auto_vacuum = 2 AS incremental FROM pragma_auto_vacuum`),
});
const observeSchema = SqlSchema.findOne({
    Request: Schema.Array(Schema.String),
    Result: Schema.Struct({ observed: Schema.fromJsonString(ObservedSchema) }),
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
                    'virtual', json((SELECT json_group_array(json_object('name', r.name, 'sql', r.sql)) FROM relations r WHERE r.type = 'virtual'))
                ) AS observed`,
        ),
});

// --- [INSPECTION]

const unpreservedForeignKey = ({ clause, deferClause }: Pick<ForeignKeyTableConstraint, 'clause' | 'deferClause'>) => deferClause !== undefined || clause.args.some(({ type }) => type === 'MatchRefArg');
const unpreservedColumnConstraint = Match.type<ColumnConstraint>().pipe(
    Match.discriminatorsExhaustive('type')({
        NotNullColumnConstraint: ({ conflictClause }) => conflictClause !== undefined,
        DefaultColumnConstraint: Function.constFalse,
        GeneratedColumnConstraint: Function.constFalse,
        ForeignKeyColumnConstraint: unpreservedForeignKey,
        PrimaryKeyColumnConstraint: Function.constTrue,
        UniqueColumnConstraint: Function.constTrue,
        CheckColumnConstraint: Function.constTrue,
        CollateColumnConstraint: Function.constTrue,
        DeferColumnConstraint: Function.constTrue,
    }),
);
const constraintColumns = (constraint: TableConstraint): readonly string[] => {
    const names = new Set<string>();
    traverse(constraint, {
        keys: { FunctionCallExpr: ['args', 'orderBy', 'filterOver'], FunctionCallStarExpr: ['filterOver'] },
        nodes: {
            Id: ({ name }) => {
                names.add(name.toLowerCase());
            },
            QualifiedExpr: ({ column }) => {
                names.add(column.text.toLowerCase());
            },
        },
    });
    return [...names];
};
const unpreservedTableColumns = Match.type<TableConstraint>().pipe(
    Match.discriminatorsExhaustive('type')({
        PrimaryKeyTableConstraint: constraintColumns,
        UniqueTableConstraint: constraintColumns,
        CheckTableConstraint: constraintColumns,
        ForeignKeyTableConstraint: (constraint) => (unpreservedForeignKey(constraint) ? constraint.columns.map(({ colName }) => colName.text.toLowerCase()) : []),
    }),
);

// --- [DIALECT]

const inlineComment = ((sql, _, identity) => ({ inline: sql.literal(` /* ${Formatter.formatJson(identity).replaceAll('*/', String.raw`*\/`)} */`) }) as const) satisfies Engine['Service']['comment'];
const decodeHighlights = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.NullOr(Schema.String))));
const valueSource: Engine['Service']['rows']['valueSource'] = (sql, body) => sql`json_each(${body}) e`;
const domainChecks: Partial<Record.ReadonlyRecord<Column['kind'], (sql: SqlClient.SqlClient, subject: Statement.Fragment) => readonly Statement.Fragment[]>> = {
    boolean: (sql, subject) => [sql`${subject} IN (0, 1)`],
    json: (sql, subject) => [sql`json_valid(${subject})`],
};
const baseDialect: Omit<Engine['Service'], 'transformQueryNames' | 'plan' | 'fulltext' | 'refusals' | 'rows'> = {
    type: ({ kind }) => columnTypes[kind],
    constant: ({ kind }, value) =>
        Match.value(columnTypes[kind]).pipe(
            Match.whenOr('INTEGER', 'REAL', () => `${value}`),
            Match.orElse(() => Reconciliation.literal(`${value}`)),
        ),
    codePoints: (sql, subject) => sql`length(${subject})`,
    cased: (sql, subject, casing) => sql`${sql.literal(casing)}(${subject}) = ${subject}`,
    domain: (sql, subject, kind) => domainChecks[kind]?.(sql, subject) ?? [],
    generatedExpression: (sql, { kind }, { from, jsonPath }) => sql.join(' ', false)([sql`${sql(from)}`, kind === 'json' ? '->' : '->>', Reconciliation.literal(jsonPath)]),
    generatedClause: (sql, expression) => sql`AS (${expression}) VIRTUAL`,
    constraint: (_, __, text) => text,
    casefold: (sql, name) => sql`${sql(name)} COLLATE NOCASE`,
    methods: ['btree'],
    covering: (sql, { unique, include }) => ({ keys: unique ? [] : include.map((name) => sql`${sql(name)}`), clause: [] }),
    suffix: (sql, { withoutRowid }) => sql.literal(withoutRowid ? ' STRICT, WITHOUT ROWID' : ' STRICT'),
    rename: (sql, from, to) => sql`ALTER TABLE ${sql(from)} RENAME TO ${to}`,
    comment: inlineComment,
    transactional: true,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const sqliteDialect = <const F extends boolean = true>(
    { config: { transformQueryNames = Function.identity, filename, readonly, readwrite } }: { readonly config: { readonly transformQueryNames?: ((name: string) => string) | undefined; readonly filename?: string; readonly readonly?: boolean | undefined; readonly readwrite?: boolean | undefined } },
    { reserved = [], streaming = false, transactional = true, batched = false, fulltext }: { readonly reserved?: readonly string[]; readonly streaming?: boolean; readonly transactional?: boolean; readonly batched?: boolean; readonly fulltext?: F } = {},
): Effect.Effect<Context.Context<Engine | typeof Engine.Writes.Identifier | (true extends F ? typeof Engine.Search.Identifier : never)>> => {
    const searching = fulltext !== false;
    const persisted =
        readonly !== true &&
        readwrite !== false &&
        Option.exists(
            Option.fromUndefinedOr(filename?.trim()),
            (named) =>
                persistent.test(named) &&
                (!named.startsWith('file:') ||
                    Option.exists(
                        Option.fromNullOr(URL.parse(named)),
                        ({ pathname, searchParams }) => pathname !== '/' && pathname !== '/:memory:' && searchParams.get('vfs') !== 'memdb' && !/^(?:ro|memory)$/u.test(searchParams.get('mode') ?? '') && !/^(?:[1-9]|true$|yes$|on$)/iu.test(searchParams.get('immutable') ?? ''),
                    )),
        );
    const writes = Engine.Writes.of({
        batched,
        jsonField: (sql, field) => sql`e.value ->> ${sql.literal(Reconciliation.literal(`$.${Formatter.formatJson(field)}`))}`,
        rowSource: (sql, body) => sql`${valueSource(sql, body)} WHERE true`,
        upsert: ({ sql, prefix, onConflictDoNothing, keys, identity, insertInto, aliases }, body, set) => {
            const inserted = insertInto(body, sql`${identity}, ${sql.literal('1')} AS ${aliases.inserted}`, onConflictDoNothing);
            return Array.match(set, {
                onEmpty: () => Array.of(inserted),
                onNonEmpty: (updatable) => {
                    const offered = sql.csv(updatable.map(({ name }) => sql`excluded.${sql(name)}`));
                    const conflict = sql`ON CONFLICT (${keys()}) DO UPDATE SET (${sql.csv(updatable.map(({ name }) => sql`${sql(name)}`))}) = (${offered}) WHERE (${sql.csv(updatable.map(({ name }) => sql`${prefix}${sql(name)}`))}) IS DISTINCT FROM (${offered})`;
                    return [inserted, insertInto(body, sql`${identity}, ${sql.literal('0')} AS ${aliases.inserted}`, conflict)];
                },
            });
        },
        ensure: ({ sql, table, prefix, order, onConflictDoNothing, keys, projection, insertInto }, body) => [insertInto(body, sql.literal('1'), onConflictDoNothing), sql`SELECT ${projection()} FROM ${table} WHERE (${keys()}) IN (SELECT ${order} FROM ${valueSource(sql, body)}) ORDER BY ${keys(prefix)}`],
    });
    const ddl: Omit<Engine['Service'], 'transformQueryNames' | 'plan'> = {
        ...baseDialect,
        ...(searching
            ? {
                  fulltext: (sql, tableName, { columns, tokenizer }) => {
                      const name = `${tableName}_fts`;
                      const virtual = sql(name);
                      const table = sql(tableName);
                      const values = sql.csv(columns.map((entry) => sql`${sql(entry.name)}`));
                      const row = (prefix: string) => sql.csv(columns.map((entry) => sql`${sql.literal(prefix)}.${sql(entry.name)}`));
                      const inserted = sql`INSERT INTO ${virtual} ("rowid", ${values}) VALUES (NEW."rowid", ${row('NEW')});`;
                      const deleted = sql`INSERT INTO ${virtual} (${virtual}, "rowid", ${values}) VALUES ('delete', OLD."rowid", ${row('OLD')});`;
                      const trigger = (event: 'insert' | 'delete' | 'update', body: Statement.Fragment) => {
                          const triggerName = `${name}_${event}`;
                          return { name: triggerName, create: sql`CREATE TRIGGER ${sql(triggerName)} AFTER ${sql.literal(event.toUpperCase())} ON ${table} BEGIN ${body} END` };
                      };
                      const spec = Table.Tokenizer.$match(tokenizer, { Trigram: () => 'trigram', Words: ({ tokenize: configured }) => configured });
                      return {
                          indexes: [],
                          virtual: Option.some({
                              name,
                              create: sql`CREATE VIRTUAL TABLE ${virtual} USING fts5 (${values}, content = ${sql.literal(Reconciliation.literal(tableName))}, content_rowid = 'rowid', tokenize = ${sql.literal(Reconciliation.literal(spec))})`,
                              triggers: [trigger('insert', inserted), trigger('delete', deleted), trigger('update', sql`${deleted} ${inserted}`)],
                              rebuild: sql`INSERT INTO ${virtual} (${virtual}) VALUES ('rebuild')`,
                          }),
                      };
                  },
              }
            : {}),
        refusals: (table) => {
            const all = Record.values(table.columns);
            const unkeyed = searching && Option.isSome(table.search) && (table.withoutRowid || !all.some(({ name, kind }) => kind === 'integer' && Equal.equals(table.key, [name])));
            const folded = new Set(table.indexes.flatMap(({ keys }) => keys.filter(Struct.get('casefold')).map(Struct.get('column'))));
            return [
                ...ReconciliationError.unsupported(table.name, 'reserved', all.filter(({ name }) => rowidAliases.has(name.toLowerCase())).map(Struct.get('name'))),
                ...(unkeyed ? ReconciliationError.unsupported(table.name, 'search', table.key) : []),
                ...ReconciliationError.unsupported(table.name, 'casefold', all.filter(({ name, ascii }) => !ascii && folded.has(name)).map(Struct.get('name'))),
            ];
        },
        transactional,
        ...(persisted
            ? {
                  open: (sql) =>
                      readAutoVacuum(undefined).pipe(
                          Effect.provideService(SqlClient.SqlClient, sql),
                          Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die),
                          Effect.flatMap(({ incremental }) => sql`PRAGMA auto_vacuum = INCREMENTAL`.pipe(Effect.andThen(sql`VACUUM`), Effect.when(Effect.succeed(!incremental)))),
                          Effect.andThen(sql`PRAGMA incremental_vacuum`),
                          Effect.andThen(sql`PRAGMA synchronous = NORMAL`),
                          Effect.andThen(sql`PRAGMA optimize = 0x10002`),
                      ),
              }
            : {}),
        rows: {
            element: (sql, { kind }, text) => (kind === 'blob' ? sql`unhex(${text})` : text),
            valueSource,
            read: (sql, { name, stringEncoded }, scope) => (stringEncoded ? sql`CAST(${scope}${sql(name)} AS TEXT) AS ${sql(name)}` : sql`${scope}${sql(name)}`),
            insert: (context, body) => context.batch(writes).insertInto(body, context.projection()),
            streaming,
        },
    };
    const engine = Context.make(Engine, {
        ...ddl,
        transformQueryNames,
        plan: Effect.fnUntraced(function* (sql: SqlClient.SqlClient, catalog: Catalog) {
            const [{ observed }, compiled] = yield* Effect.all([observeSchema(reserved).pipe(Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die), Effect.provideService(SqlClient.SqlClient, sql)), Reconciliation.ddl(sql, ddl, catalog)], { concurrency: 'unbounded' });
            const resolved = compiled.diff(
                observed.tables.map(({ columns, ...table }) => {
                    const parsed = parseStmt(table.sql);
                    return Option.match(parsed.status === 'ok' && parsed.root.type === 'CreateTableStmt' && parsed.root.body.type === 'ColumnsAndConstraintsCreateTableBody' ? Option.some({ nameSpan: parsed.root.tblName.objName.span, body: parsed.root.body }) : Option.none(), {
                        onNone: () => ({ ...table, autoincrement: false, identity: Option.none<typeof Reconciliation.Identity.Type>(), columns: columns.map((column) => ({ ...column, identity: Option.none<typeof Reconciliation.Identity.Type>(), constrained: false })) }),
                        onSome: ({ nameSpan, body }) => {
                            const [, comments] = Array.mapAccum(Array.fromIterable(tokenize(table.sql, { emitTrivia: true })), -1, (anchor, { type, text, span }) =>
                                Match.value(tokenName(type)).pipe(
                                    Match.when('SPACE', () => [anchor, Option.none()] as const),
                                    Match.when('COMMENT', () => [anchor, text.startsWith('/*') ? Option.all([Option.some(anchor), Reconciliation.Identity.decode(text.slice(2, -2).trim())]) : Option.none()] as const),
                                    Match.orElse(() => [span.offset + span.length, Option.none()] as const),
                                ),
                            );
                            const identities = new Map(Array.getSomes(comments));
                            const identityAt = ({ offset, length }: { readonly offset: number; readonly length: number }) => Option.fromUndefinedOr(identities.get(offset + length));
                            const tableConstraints = body.constraints ?? [];
                            const tableConstrained = new Set(tableConstraints.flatMap(({ constraint }) => unpreservedTableColumns(constraint)));
                            const parsedColumns = new Map(body.columns.map(({ colName, constraints }) => [colName.text.toLowerCase(), { identity: identityAt(colName.span), constrained: constraints.some(({ constraint }) => unpreservedColumnConstraint(constraint)) }]));
                            return {
                                ...table,
                                autoincrement:
                                    body.columns.some(({ constraints }) => constraints.some(({ constraint }) => constraint.type === 'PrimaryKeyColumnConstraint' && constraint.autoIncrement)) || tableConstraints.some(({ constraint }) => constraint.type === 'PrimaryKeyTableConstraint' && constraint.autoIncrement),
                                identity: identityAt(nameSpan),
                                columns: columns.map((column) => {
                                    const normalized = column.name.toLowerCase();
                                    const inspected = parsedColumns.get(normalized);
                                    return { ...column, identity: inspected?.identity ?? Option.none(), constrained: (inspected?.constrained ?? false) || tableConstrained.has(normalized) };
                                }),
                            };
                        },
                    });
                }),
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
                const declaredReferenceColumns = HashSet.fromIterable(entry.foreignKeys.map(Struct.get('columns')));
                const wantedIndexes = entry.indexes.map((index) => ({ ...index, created: index.text([]), previousName: entry.previousIdentifier(index.parts) }));
                const declaredIndexes = new Map(wantedIndexes.map((index) => [index.name, index]));
                const priorIndexNames = new Set(wantedIndexes.filter(({ name, previousName }) => previousName !== name).map(Struct.get('previousName')));
                const [dropped, retained] = Array.partition(
                    entry.live.indexes,
                    Filter.fromPredicate(
                        (row) =>
                            entry.retiredIndexes.includes(row.name) ||
                            priorIndexNames.has(row.name) ||
                            row.keys.some(({ name }) => name !== null && dropping.has(name)) ||
                            Option.fromUndefinedOr(declaredIndexes.get(row.name)).pipe(
                                Option.match({
                                    onNone: Function.constFalse,
                                    onSome: (declared) =>
                                        Option.match(declared.declared, {
                                            onNone: Function.constTrue,
                                            onSome: ({ keys, unique, include, where }) => {
                                                const observedKeys = row.keys.map(({ name, collation, descending }) => ({ name: name === null ? name : entry.renamed(name), collation, descending }));
                                                const declaredKeys = [...keys.map(({ column, casefold }) => ({ name: column, collation: casefold ? 'NOCASE' : 'BINARY', descending: false })), ...(unique ? [] : include).map((name) => ({ name, collation: 'BINARY', descending: false }))];
                                                return row.unique !== unique || row.partial !== Array.isReadonlyArrayNonEmpty(where) || !Equal.equals(observedKeys, declaredKeys) || (row.partial && row.sql !== declared.created.compile(true)[0]);
                                            },
                                        }),
                                }),
                            ),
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
                edges: tables
                    .flatMap((entry, target) =>
                        Array.filterMap(entry.foreignKeys, ({ target: parent }) => {
                            const source = positions.get(parent);
                            return source === undefined ? Result.failVoid : Result.succeed({ source, target, data: undefined });
                        }),
                    )
                    .map((edge, index) => ({ ...edge, index })),
            });
            const rebuiltSet = new Set(rebuildGraph.pipe(Graph.dfs({ start: Graph.findNodes(rebuildGraph, Struct.get('needsRebuild')) }), Graph.values));
            const virtualSql = new Map(observed.virtual.map(({ name, sql: definition }) => [name, definition]));
            const [rebuilds, unbuilt] = Array.partition(
                tables.map((entry) => {
                    const recreated = rebuiltSet.has(entry);
                    return {
                        ...entry,
                        recreated,
                        search: Option.match(entry.virtual, {
                            onNone: () => ({ recreate: false, dropped: Array.empty<Statement.Statement<object>>(), created: Array.empty<Statement.Statement<object>>() }),
                            onSome: (virtual) => {
                                const existing = virtualSql.get(virtual.name);
                                const recreate = existing !== virtual.create.compile(true)[0];
                                const previousVirtual = `${entry.live.name}_fts`;
                                const staleVirtual = [...(existing !== undefined && recreate ? [virtual.name] : []), ...(previousVirtual !== virtual.name && virtualSql.has(previousVirtual) ? [previousVirtual] : [])];
                                const triggers = recreated ? [] : entry.live.triggers.filter(({ name }) => name.startsWith(`${entry.live.name}_fts_`) || name.startsWith(`${virtual.name}_`));
                                const expected = new Map(virtual.triggers.map(({ name, create }) => [name, create.compile(true)[0]]));
                                const currentNames = new Set(triggers.filter((row) => expected.get(row.name) === row.sql).map(Struct.get('name')));
                                return {
                                    recreate,
                                    dropped: [...staleVirtual.map((name) => sql`DROP TABLE ${sql(name)}`), ...triggers.filter(({ name }) => !currentNames.has(name)).map(({ name }) => sql`DROP TRIGGER ${sql(name)}`)],
                                    created: [...(recreate ? [virtual.create] : []), ...virtual.triggers.filter(({ name }) => !currentNames.has(name)).map(Struct.get('create')), ...(recreate ? [virtual.rebuild] : [])],
                                };
                            },
                        }),
                    };
                }),
                Filter.fromPredicate(Struct.get('recreated')),
            );
            const stagingByName = new Map(rebuilds.map(({ declared, staging }) => [declared.name, staging]));
            const stagingName = (name: string) => stagingByName.get(name) ?? name;
            const rebuilding = rebuilds.map((entry) => {
                const kept = entry.retained.filter(({ hidden }) => hidden === 0);
                const copiedColumns = [...entry.fields.filter(({ definition, found }) => Option.isNone(definition.column.generated) && Option.isSome(found)).map(({ definition }) => definition.column.name), ...kept.map(Struct.get('name'))];
                const copied = sql.csv([...(entry.live.withoutRowid || entry.declared.withoutRowid ? [] : [quoted('rowid')]), ...copiedColumns.map(quoted)]);
                const liveColumns = sql.csv([...(entry.live.withoutRowid ? [] : [quoted('rowid')]), ...entry.live.columns.map(({ name }) => quoted(entry.renamed(name)))]);
                const elements = [
                    ...kept.map(({ name, type, required, default: stored, identity }) => {
                        const inline = Option.match(identity, { onNone: () => sql.literal(''), onSome: (stamp) => inlineComment(sql, name, stamp).inline });
                        return sql.join(' ', false)([sql`${sql(name)}${inline}`, Option.getOrElse(type, () => 'ANY'), ...(required ? ['NOT NULL'] : []), ...Option.toArray(stored).map((value) => `DEFAULT ${value}`)]);
                    }),
                    ...entry.undeclaredReferences.map(({ columns, target, to, onDelete, onUpdate }) =>
                        sql.join(' ', false)(['FOREIGN KEY', sql`(${sql.csv(columns.map(quoted))})`, 'REFERENCES', quoted(stagingName(target)), ...(Array.isReadonlyArrayNonEmpty(to) ? [sql`(${sql.csv(to.map(quoted))})`] : []), `ON UPDATE ${onUpdate} ON DELETE ${onDelete}`]),
                    ),
                ];
                return {
                    ...entry,
                    create: entry.create({ target: Function.flow(stagingName, quoted), elements, autoincrement: entry.live.autoincrement, claimed: entry }),
                    copy: sql`WITH live(${liveColumns}) AS (SELECT ${sql.literal(entry.live.withoutRowid ? '*' : '"rowid", *')} FROM ${entry.table}) INSERT INTO ${quoted(entry.staging)} (${copied}) SELECT ${copied} FROM live`,
                };
            });
            const sequences = Record.fromIterableWith(
                rebuilding.filter(({ live }) => live.autoincrement),
                ({ declared: { name }, staging }) => [name, staging],
            );
            const needsOptimize =
                resolved.created.some(({ indexes, virtual }) => Array.isReadonlyArrayNonEmpty(indexes) || Option.isSome(virtual)) ||
                unbuilt.some(({ missing, search }) => Array.isReadonlyArrayNonEmpty(missing) || search.recreate) ||
                rebuilding.some(({ indexes, search }) => Array.isReadonlyArrayNonEmpty(indexes) || search.recreate);
            return yield* resolved.plan({
                findings: rebuilds.flatMap((entry) => ReconciliationError.unsupported(entry.declared.name, 'retained', entry.retained.filter(({ hidden, constrained }) => hidden !== 0 || constrained).map(Struct.get('name')))),
                replaced: rebuilds.map(({ live }) => live.name),
                populated: tables.filter(({ owned, required, live }) => Array.isReadonlyArrayNonEmpty(required) && (!owned || populated.has(live.name))).map(({ live }) => live.name),
                concurrently: Effect.void,
                drifted: ({ live }, { definition, found }) => live.strict && Option.exists(found, ({ type, required, default: stored }) => !Option.contains(type, definition.type) || required === definition.column.nullable || !Equal.equals(stored, definition.defaultSql)),
                preamble: [],
                opening: Array.isReadonlyArrayNonEmpty(rebuilds) || Array.isReadonlyArrayNonEmpty(resolved.removed) ? [sql`PRAGMA defer_foreign_keys = on`] : [],
                statements: [
                    ...resolved.removed.flatMap((name) => (virtualSql.has(`${name}_fts`) ? [sql`DROP TABLE ${sql(`${name}_fts`)}`] : [])),
                    ...resolved.created.flatMap(({ create, indexes, virtual }) => [create(), ...indexes.map(({ text }) => text([])), ...Option.toArray(virtual).flatMap((table) => [table.create, ...table.triggers.map(Struct.get('create'))])]),
                    ...unbuilt.flatMap((entry) => [
                        ...entry.dropped.map(({ name }) => sql`DROP INDEX ${sql(name)}`),
                        ...entry.search.dropped,
                        ...entry.dropping.map(({ name }) => sql`ALTER TABLE ${entry.table} DROP COLUMN ${sql(name)}`),
                        ...entry.added.map(({ text }) => sql`ALTER TABLE ${entry.table} ADD COLUMN ${text}`),
                        ...entry.missing,
                        ...entry.search.created,
                    ]),
                    ...rebuilding.map(Struct.get('create')),
                    ...(Record.isEmptyRecord(sequences) ? [] : [sql`INSERT INTO sqlite_sequence (name, seq) SELECT m.value, s.seq FROM sqlite_sequence s JOIN json_each(${Formatter.formatJson(sequences)}) m ON m.key = s.name`]),
                    ...rebuilding.map(Struct.get('copy')),
                    ...rebuilding.map(({ table }) => sql`DROP TABLE ${table}`),
                    ...rebuilding.map(({ staging, table }) => sql`ALTER TABLE ${quoted(staging)} RENAME TO ${table}`),
                    ...rebuilding.flatMap((entry) => [
                        ...entry.indexes,
                        ...entry.undeclared.map(({ sql: definition }) => sql.unsafe(definition)),
                        ...entry.live.triggers.filter(({ name }) => !name.startsWith(`${entry.live.name}_fts_`) && !name.startsWith(`${entry.declared.name}_fts_`)).map(({ sql: definition }) => sql.unsafe(definition)),
                        ...entry.search.dropped,
                        ...entry.search.created,
                    ]),
                    ...(needsOptimize ? [sql`PRAGMA optimize`] : []),
                ],
                concurrent: [],
                undeclared: {
                    indexes: tables.flatMap(({ undeclared }) => undeclared.map(Struct.get('name'))),
                    references: tables.flatMap(({ declared, undeclaredReferences }) => undeclaredReferences.map(({ columns, target }) => ({ table: declared.name, columns, target }))),
                },
            });
        }),
    }).pipe(Context.add(Engine.Writes, writes));
    return Effect.succeed(
        Context.mergeAll(
            engine,
            ...(searching
                ? [
                      Context.make(Engine.Search, ({ sql, name, table, prefix, keys, projection, aliases }, { searchable, text, pattern, marks, limit }) => {
                          const virtual = sql(`${name}_fts`);
                          const shortTrigram = Table.Tokenizer.$is('Trigram')(searchable.tokenizer) && Iterator.from(text).drop(2).next().done === true;
                          const marked = Option.match(marks, {
                              onNone: () => sql.literal('NULL'),
                              onSome: ({ open, close }) => sql`json_object(${sql.csv(searchable.columns.flatMap((entry, index) => [Reconciliation.literal(entry.name), shortTrigram ? sql`${virtual}.${sql(entry.name)}` : sql`highlight(${virtual}, ${sql.literal(index.toString())}, ${open}, ${close})`]))})`,
                          });
                          const filter = shortTrigram
                              ? sql.or(searchable.columns.map((entry) => sql`${virtual}.${sql(entry.name)} LIKE ${pattern} ESCAPE '\\'`))
                              : sql`${virtual} MATCH ${Table.Tokenizer.$match(searchable.tokenizer, { Trigram: () => [text], Words: () => text.trim().split(/\s+/u) })
                                    .map((term) => `"${term.replaceAll('"', '""')}"`)
                                    .join(' ')}`;
                          const rank = shortTrigram ? sql.literal('0') : sql`-${virtual}."rank"`;
                          const order = shortTrigram ? keys(prefix) : sql`${virtual}."rank", ${keys(prefix)}`;
                          const statement = sql`SELECT ${projection(prefix)}, ${rank} AS ${aliases.rank}, ${marked} AS ${aliases.highlight} FROM ${virtual} JOIN ${table} ON ${table}."rowid" = ${virtual}."rowid" WHERE ${filter} ORDER BY ${order} LIMIT ${limit}`;
                          return marks.pipe(
                              Option.filter(() => shortTrigram),
                              Option.match({
                                  onNone: () => statement,
                                  onSome: ({ open, close }) => {
                                      const alias = aliases.highlight.value;
                                      const matcher = new RegExp(RegExp.escape(text), 'giu');
                                      const replacement = [open, close].map((mark) => mark.replaceAll('$', '$$$$')).join('$&');
                                      return Effect.map(
                                          statement,
                                          Array.map((row) =>
                                              Option.match(decodeHighlights(row[alias]), {
                                                  onNone: () => row,
                                                  onSome: (decoded) => ({ ...row, [alias]: Formatter.formatJson(Record.map(decoded, (value) => value?.replaceAll(matcher, replacement) ?? null)) }),
                                              }),
                                          ),
                                      );
                                  },
                              }),
                          );
                      }),
                  ]
                : []),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sqliteDialect };
