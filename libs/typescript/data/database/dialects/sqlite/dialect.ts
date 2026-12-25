import { Array, Context, Effect, Equal, Filter, Formatter, Function, Graph, HashSet, Match, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { SqlClient, SqlSchema, Statement } from 'effect/sql';
import { type AstNode, type ColumnConstraint, type ForeignKeyTableConstraint, type Name, parseStmt, type Span, tokenize, tokenName, traverse } from 'sqlite3-parser';
import type { Database } from '#/database';
import type { Column } from '#/schema/column';
import { ObjectIdentity } from '#/schema/object-identity';
import { Reconciliation } from '#/schema/reconciliation';
import { Table } from '#/schema/table';
import { TableDefinition } from '#/schema/table-definition';
import { SqlDialect } from '#/sql-dialect';

// --- [TYPES] ---------------------------------------------------------------------------

interface TableObject {
    readonly name: string;
    readonly kind: 'index' | 'trigger' | 'search';
    readonly virtual: Option.Option<string>;
    readonly attached: readonly { readonly type: 'index' | 'trigger'; readonly name: string; readonly sql: string }[];
}
interface DeclaredObject extends TableObject {
    readonly parts: readonly string[];
    readonly population: readonly Statement.Statement<object>[];
}
type MatchedTable = Reconciliation<ReturnType<typeof inspectTable>>['matched'][number];

// --- [VALUES] --------------------------------------------------------------------------

const columnTypes = { text: 'TEXT', uuid: 'TEXT', json: 'TEXT', instant: 'TEXT', integer: 'INTEGER', decimal: 'TEXT', real: 'REAL', boolean: 'INTEGER', blob: 'BLOB' } as const satisfies Record.ReadonlyRecord<Column['kind'], string>;
const escapeIdentifier = Statement.defaultEscape('"');
const rowidAliases: ReadonlySet<string> = new Set(['rowid', 'oid', '_rowid_']);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [QUERIES]

const readStorage = SqlSchema.findOneOption({ Request: Schema.Void, Result: Schema.Struct({ needsAutoVacuum: Schema.BooleanFromBit }), execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT auto_vacuum <> 2 AS needsAutoVacuum FROM pragma_auto_vacuum, pragma_database_list WHERE name = 'main' AND file <> ''`) });
const inspectCatalog = SqlSchema.findOne({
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
                        references: Schema.Array(Schema.Struct({ target: Schema.String, onDelete: TableDefinition.ReferentialAction, onUpdate: TableDefinition.ReferentialAction, columns: Schema.NonEmptyArray(Schema.String), to: Schema.Array(Schema.String) })),
                        objects: Schema.Array(Schema.Struct({ type: Schema.Literals(['index', 'trigger']), name: Schema.String, sql: Schema.String })),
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
                        'objects', json((SELECT json_group_array(json_object('type', m.type, 'name', m.name, 'sql', m.sql)) FROM sqlite_schema m WHERE m.type IN ('index', 'trigger') AND m.tbl_name = r.name AND m.sql IS NOT NULL)))) FROM relations r WHERE r.type = 'table')),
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

const nodesIn = (root: AstNode): readonly AstNode[] => {
    const nodes = new Set<AstNode>();
    traverse(root, {
        keys: { CreateIndexStmt: ['columns', 'whereClause'], CreateTriggerStmt: ['event', 'tblName', 'whenClause', 'commands'], ForeignKeyTableConstraint: ['columns'], FunctionCallExpr: ['args', 'orderBy', 'filterOver'], FunctionCallStarExpr: ['filterOver'] },
        enter: (node) => {
            nodes.add(node);
        },
    });
    return [...nodes];
};
const columnNames: (node: AstNode) => readonly Pick<Name, 'text' | 'span'>[] = Match.type<AstNode>().pipe(
    Match.discriminator('type')('Id', ({ name, span }) => [{ text: name, span }]),
    Match.discriminator('type')('IndexedColumn', ({ colName }) => [colName]),
    Match.discriminator('type')('QualifiedExpr', ({ column }) => [column]),
    Match.discriminator('type')('SetAssignment', ({ colNames }) => colNames),
    Match.discriminator('type')('UpdateOfTriggerEvent', ({ columns }) => columns),
    Match.orElse((): readonly Pick<Name, 'text' | 'span'>[] => []),
);
const tableNames: (node: AstNode) => readonly Pick<Name, 'text' | 'span'>[] = Match.type<AstNode>().pipe(
    Match.discriminator('type')('CreateIndexStmt', ({ tblName }) => [tblName]),
    Match.discriminator('type')('QualifiedExpr', ({ table }) => [table]),
    Match.discriminator('type')('QualifiedName', ({ objName }) => [objName]),
    Match.orElse((): readonly Pick<Name, 'text' | 'span'>[] => []),
);
const lowerText = ({ text }: Pick<Name, 'text'>) => text.toLowerCase();
const referencesIn = (definition: string, table: string) =>
    Match.value(parseStmt(definition)).pipe(
        Match.when({ status: 'ok' }, ({ root }) => {
            const nodes = nodesIn(root);
            const tables = nodes.flatMap(tableNames);
            const owners = new Set([table.toLowerCase(), 'new', 'old']);
            const alone = tables.every((name) => owners.has(lowerText(name)));
            return { tables: tables.filter((name) => lowerText(name) === table.toLowerCase()), columns: nodes.filter((node) => alone || node.type === 'UpdateOfTriggerEvent' || (node.type === 'QualifiedExpr' && owners.has(lowerText(node.table)))).flatMap(columnNames) };
        }),
        Match.orElse(() => ({ tables: [], columns: [] })),
    );
const replaceNames = (definition: string, replacements: readonly { readonly span: Span; readonly name: string }[]) => {
    const [end, parts] = Array.mapAccum(
        Array.sortWith(replacements, ({ span }) => span.offset, Order.Number),
        0,
        (start, { span, name }) => [span.offset + span.length, `${definition.slice(start, span.offset)}${escapeIdentifier(name)}`],
    );
    return [...parts, definition.slice(end)].join('');
};

const inspectTable = ({ columns, ...table }: Effect.Success<ReturnType<typeof inspectCatalog>>['observed']['tables'][number]) =>
    Match.value(parseStmt(table.sql)).pipe(
        Match.when({ status: 'ok', root: { type: 'CreateTableStmt', body: { type: 'ColumnsAndConstraintsCreateTableBody' } } }, ({ root: { tblName, body } }) => {
            const [, identityOffsets] = Array.mapAccum(tokenize(table.sql, { emitTrivia: true }), -1, (anchor, { type, text, span }) =>
                Match.value(tokenName(type)).pipe(
                    Match.whenOr('SPACE', 'COMMENT', () => [anchor, text.startsWith('/*') ? Option.all([Option.some(anchor), ObjectIdentity.decode(text.slice(2, -2).trim())]) : Option.none()] as const),
                    Match.orElse(() => [span.offset + span.length, Option.none()] as const),
                ),
            );
            const identities = new Map(Array.getSomes(identityOffsets));
            const identityAt = ({ offset, length }: Span) => Option.fromUndefinedOr(identities.get(offset + length));
            const definitions = new Map(
                body.columns.map(({ colName, constraints }) => [
                    lowerText(colName),
                    {
                        identity: identityAt(colName.span),
                        constrained: constraints.some(({ constraint }) => unpreservedColumnConstraint(constraint)),
                        sources: new Set(constraints.flatMap(({ constraint }) => (constraint.type === 'GeneratedColumnConstraint' ? nodesIn(constraint.expr).flatMap(columnNames).map(lowerText) : []))),
                    },
                ]),
            );
            const constrained = new Set(
                (body.constraints ?? [])
                    .filter(({ constraint }) => constraint.type !== 'ForeignKeyTableConstraint' || unpreservedForeignKey(constraint))
                    .flatMap(nodesIn)
                    .flatMap(columnNames)
                    .map(lowerText),
            );
            return {
                ...table,
                autoincrement: [...body.columns, body].some(({ constraints = [] }) => constraints.some(({ constraint }) => 'autoIncrement' in constraint && constraint.autoIncrement)),
                identity: identityAt(tblName.objName.span),
                columns: columns.map((column) => {
                    const definition = definitions.get(column.name.toLowerCase());
                    return { ...column, identity: definition?.identity ?? Option.none(), constrained: constrained.has(column.name.toLowerCase()) || definition?.constrained === true, sources: columns.map(Struct.get('name')).filter((name) => definition?.sources.has(name.toLowerCase())) };
                }),
            };
        }),
        Match.orElse(() => ({ ...table, autoincrement: /\bautoincrement\b/iv.test(table.sql), identity: Option.none(), columns: columns.map((column) => ({ ...column, identity: Option.none(), constrained: true, sources: [] })) })),
    );

// --- [DDL]

const searchName = (table: string) => `${table}_fts`;
const decodeHighlights = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.NullOr(Schema.String))));
const inlineComment = ((sql, _, identity) => ({ inline: sql.literal(` /* ${Formatter.formatJson(identity).replaceAll('*/', String.raw`*\/`)} */`) }) as const) satisfies SqlDialect['Service']['ddl']['comment'];
const domainChecks: Partial<Record.ReadonlyRecord<Column['kind'], (sql: SqlClient.SqlClient, subject: Statement.Fragment) => Statement.Fragment>> = { boolean: (sql, subject) => sql`${subject} IN (0, 1)`, json: (sql, subject) => sql`json_valid(${subject})` };
const ddlWithoutFulltext: SqlDialect['Service']['ddl'] = {
    type: ({ kind }) => columnTypes[kind],
    constant: ({ kind }, value) =>
        Match.value(columnTypes[kind]).pipe(
            Match.whenOr('INTEGER', 'REAL', () => `${value}`),
            Match.orElse(() => Reconciliation.quoteLiteral(`${value}`)),
        ),
    codePoints: (sql, subject) => sql`length(${subject})`,
    caseCheck: (sql, subject, casing) => sql`${sql.literal(casing)}(${subject}) = ${subject}`,
    domainChecks: (sql, subject, kind) => Array.fromNullishOr(domainChecks[kind]?.(sql, subject)),
    generatedExpression: (sql, { kind }, { from, jsonPath }) => sql.join(' ', false)([sql`${sql(from)}`, kind === 'json' ? '->' : '->>', Reconciliation.quoteLiteral(jsonPath)]),
    generatedClause: (sql, expression) => sql`AS (${expression}) VIRTUAL`,
    constraint: (_, __, text) => text,
    comment: inlineComment,
    indexMethods: ['btree'],
    casefold: (sql, name) => sql`${sql(name)} COLLATE NOCASE`,
    covering: (sql, { unique, include }) => ({ keys: unique ? [] : include.map((name) => sql`${sql(name)}`), clause: [] }),
    tableOptions: (sql, { withoutRowid }) => sql.literal(withoutRowid ? ' STRICT, WITHOUT ROWID' : ' STRICT'),
    rename: (sql, from, to) => sql`ALTER TABLE ${sql(from)} RENAME TO ${to}`,
    verify: ({ columns, indexes }) => {
        const casefoldColumns = new Set(indexes.flatMap(({ keys }) => keys.filter(Struct.get('casefold')).map(Struct.get('column'))));
        return [
            { option: 'fields', columns: columns.filter(({ name }) => rowidAliases.has(name.toLowerCase())).map(Struct.get('name')), detail: 'take a name of the row id' },
            { option: 'indexes', columns: columns.filter(({ name, ascii }) => !ascii && casefoldColumns.has(name)).map(Struct.get('name')), detail: 'fold case which SQLite does for ASCII text alone' },
        ];
    },
};
const fulltextDdl: SqlDialect['Service']['ddl'] = {
    ...ddlWithoutFulltext,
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
                create: sql`CREATE VIRTUAL TABLE ${virtual} USING fts5 (${values}, content = ${sql.literal(Reconciliation.quoteLiteral(tableName))}, content_rowid = 'rowid', tokenize = ${sql.literal(Reconciliation.quoteLiteral(spec))})`,
                triggers: Record.collect({ insert: inserted, delete: deleted, update: sql`${deleted} ${inserted}` }, (event, body) => {
                    const triggerName = `${name}_${event}`;
                    return { name: triggerName, create: sql`CREATE TRIGGER ${sql(triggerName)} AFTER ${sql.literal(event.toUpperCase())} ON ${table} BEGIN ${body} END` };
                }),
                rebuild: sql`INSERT INTO ${virtual} (${virtual}) VALUES ('rebuild')`,
            }),
        };
    },
    verify: (table) => [
        ...ddlWithoutFulltext.verify(table),
        { option: 'fulltext', columns: Option.isNone(table.fulltext) || (!table.withoutRowid && table.columns.some(({ name, kind }) => kind === 'integer' && Equal.equals(table.key, [name]))) ? [] : table.key, detail: 'needs one integer key and a row id to index by' },
    ],
};

// --- [ROWS]

const rowsOf = (sql: Statement.Constructor): Omit<SqlDialect['Service']['rows'], 'streaming'> => ({
    castText: ({ kind }, text) => (kind === 'blob' ? sql`unhex(${text})` : text),
    read: ({ name, stringEncoded }, scope) => (stringEncoded ? sql`CAST(${scope}${sql(name)} AS TEXT) AS ${sql(name)}` : sql`${scope}${sql(name)}`),
    extractField: (column) => rowsOf(sql).castText(column, sql`e.value ->> ${sql.literal(Reconciliation.quoteLiteral(`$.${Formatter.formatJson(column.name)}`))}`),
    valueSource: (body) => sql`json_each(${body}) e`,
    rowSource: (body) => sql`json_each(${body}) e`,
    ranked: ({ kind }, operand) => (kind === 'decimal' ? sql`CAST(${operand} AS REAL)` : operand),
});
const writes: Omit<NonNullable<SqlDialect['Service']['writes']>, 'batched'> = {
    upsert: ({ sql, prefix, aliases, returnedKey, onConflict, insertInto }, body, updated) => {
        const listed = (scope: Statement.Fragment) => sql.csv(updated.map((name) => sql`${scope}${sql(name)}`));
        const proposed = listed(sql.literal('excluded.'));
        const insertWith = (action: string | Statement.Fragment, inserted: 0 | 1) => insertInto(body, onConflict(action), sql`RETURNING ${returnedKey}, ${sql.literal(`${inserted}`)} AS ${aliases.inserted}`);
        return [insertWith('DO NOTHING', 1), ...(Array.isReadonlyArrayNonEmpty(updated) ? [insertWith(sql`DO UPDATE SET (${listed(sql.literal(''))}) = (${proposed}) WHERE (${listed(prefix)}) IS DISTINCT FROM (${proposed})`, 0)] : [])];
    },
    ensure: ({ onConflict, insertInto, find }, body) => [insertInto(body, onConflict('DO NOTHING')), find(body)],
};
const search: NonNullable<SqlDialect['Service']['search']> = ({ sql, name, table, prefix, keys, projection, aliases }, { fulltext: { columns, tokenizer }, text, pattern, marks, limit, filter: selected }) => {
    const virtual = sql(searchName(name));
    const { filter, rank, order, highlight, unmarked } =
        Table.Tokenizer.$is('Trigram')(tokenizer) && Iterator.from(text).drop(2).next().done === true
            ? { filter: sql.or(columns.map((entry) => sql`${virtual}.${sql(entry.name)} LIKE ${pattern} ESCAPE '\\'`)), rank: sql.literal('0'), order: keys(prefix), highlight: (column: string) => sql`${virtual}.${sql(column)}`, unmarked: marks }
            : {
                  filter: sql`${virtual} MATCH ${Table.Tokenizer.$match(tokenizer, { Trigram: () => [text], Words: () => text.trim().split(/\s+/v) })
                      .map((term) => `"${term.replaceAll('"', '""')}"`)
                      .join(' ')}`,
                  rank: sql`-${virtual}."rank"`,
                  order: sql`${virtual}."rank", ${keys(prefix)}`,
                  highlight: (_: string, index: number, { open, close }: Option.Option.Value<typeof marks>) => sql`highlight(${virtual}, ${sql.literal(index.toString())}, ${open}, ${close})`,
                  unmarked: Option.none(),
              };
    const highlights = Option.match(marks, { onNone: () => sql.literal('NULL'), onSome: (pair) => sql`json_object(${sql.csv(columns.flatMap((entry, index) => [Reconciliation.quoteLiteral(entry.name), highlight(entry.name, index, pair)]))})` });
    const statement = sql`SELECT ${projection(prefix)}, ${rank} AS ${aliases.rank}, ${highlights} AS ${aliases.highlight} FROM ${virtual} JOIN ${table} ON ${table}."rowid" = ${virtual}."rowid" WHERE ${filter} AND ${selected} ORDER BY ${order} LIMIT ${limit}`;
    return Option.match(unmarked, {
        onNone: () => statement,
        onSome: ({ open, close }) => {
            const alias = aliases.highlight.value;
            const matcher = new RegExp(RegExp.escape(text), 'giu');
            return Effect.map(
                statement,
                Array.map((row) => Option.match(decodeHighlights(row[alias]), { onNone: () => row, onSome: (decoded) => ({ ...row, [alias]: Formatter.formatJson(Record.map(decoded, (value) => value?.replaceAll(matcher, (occurrence) => `${open}${occurrence}${close}`) ?? null)) }) })),
            );
        },
    });
};

// --- [OBJECTS]

const declaredObjects = ({ indexes, virtual }: Pick<MatchedTable, 'indexes' | 'virtual'>) => [
    ...indexes.map(({ name, parts, text }): DeclaredObject => ({ name, parts, kind: 'index', virtual: Option.none(), attached: [{ type: 'index', name, sql: textOf(text([])) }], population: [] })),
    ...Option.toArray(virtual).map(({ name, create, triggers, rebuild }): DeclaredObject => ({ name, parts: ['fts'], kind: 'search', virtual: Option.some(textOf(create)), attached: triggers.map((trigger) => ({ type: 'trigger', name: trigger.name, sql: textOf(trigger.create) })), population: [rebuild] })),
];
const matchObjects = (entry: MatchedTable, virtualTables: Record.ReadonlyRecord<string, string>) => {
    const { live, declared } = entry;
    const dropping = new Set(entry.dropping.map(({ name }) => name.toLowerCase()));
    const renames = new Map(entry.renames.map(({ from, to }) => [from.toLowerCase(), to]));
    const isTableRenamed = live.name !== declared.name;
    const objects = live.objects.map((object) => {
        const { tables, columns } = isTableRenamed || dropping.size > 0 || renames.size > 0 ? referencesIn(object.sql, live.name) : { tables: [], columns: [] };
        const reads = new Set(columns.map(lowerText).map((name) => (renames.get(name) ?? name).toLowerCase()));
        const renamed = columns.flatMap(({ text, span }) => Array.fromNullishOr(renames.get(text.toLowerCase())).map((name) => ({ span, name })));
        return { ...object, sql: replaceNames(object.sql, [...(isTableRenamed ? tables.map(({ span }) => ({ span, name: declared.name })) : []), ...renamed]), severed: !reads.isDisjointFrom(dropping), renamed: isTableRenamed || Array.isReadonlyArrayNonEmpty(renamed) };
    });
    const searches = Array.dedupe([live.name, declared.name].map(searchName));
    const [fulltextTriggers, attached] = Array.partition(
        objects,
        Filter.fromPredicate(({ type, name }) => type === 'trigger' && searches.some((owner) => name.startsWith(`${owner}_`))),
    );
    const liveObjects = [
        ...attached.map((object) => ({ name: object.name, kind: object.type, virtual: Option.none<string>(), attached: [object] })),
        ...searches.map((name) => ({ name, kind: 'search' as const, virtual: Record.get(virtualTables, name), attached: fulltextTriggers.filter((trigger) => trigger.name.startsWith(`${name}_`)) })).filter(({ virtual, attached: triggers }) => Option.isSome(virtual) || Array.isReadonlyArrayNonEmpty(triggers)),
    ];
    const severed = ({ kind, attached: definitions }: (typeof liveObjects)[number]) => kind !== 'trigger' && definitions.some((object) => object.severed || (kind === 'search' && object.renamed));
    return entry.align(declaredObjects(entry), liveObjects, { fits: (row, item) => row.name === item.name && Equal.equals(definitionsOf(row), definitionsOf(item)), severed });
};
const definitionsOf = ({ virtual, attached }: Pick<TableObject, 'virtual' | 'attached'>) => HashSet.fromIterable([...Option.toArray(virtual), ...attached.map(Struct.get('sql'))]);
const textOf = (statement: Statement.Statement<object>) => statement.compile(true)[0];
const differs = ({ type, required, default: storedDefault }: MatchedTable['live']['columns'][number], definition: MatchedTable['definitions'][number]) => !Option.contains(type, definition.type) || required === definition.column.nullable || !Equal.equals(storedDefault, definition.defaultSql);

// --- [DIALECT]

const sqliteDialect = <const Fulltext extends boolean = true>(
    client: SqlClient.SqlClient & { readonly config: { readonly transformQueryNames?: ((name: string) => string) | undefined; readonly filename?: string; readonly readonly?: boolean | undefined; readonly readwrite?: boolean | undefined } },
    { reserved = [], streaming = false, transactional = true, batched = false, fulltext }: { readonly reserved?: readonly string[] | undefined; readonly streaming?: boolean | undefined; readonly transactional?: boolean | undefined; readonly batched?: boolean | undefined; readonly fulltext?: Fulltext | undefined } = {},
): Effect.Effect<Context.Context<SqlDialect<'writes' | (true extends Fulltext ? 'search' : never)>>> => {
    const { transformQueryNames = Function.identity, filename, readonly, readwrite } = client.config;
    const ddl = fulltext === false ? ddlWithoutFulltext : fulltextDdl;
    const writable = filename !== undefined && readonly !== true && readwrite !== false && !/^\s*file:.*[&?](?:mode=ro|immutable=(?:[1-9]|on|true|yes))/iv.test(filename);
    return Effect.succeed(
        Context.make(SqlDialect.withCapabilities<'writes' | 'search'>(), {
            transformQueryNames,
            transactional,
            ddl,
            rows: { ...rowsOf(client), streaming },
            writes: { ...writes, batched },
            search,
            maintain: (sql) =>
                (writable ? readStorage(undefined) : Effect.succeedNone).pipe(
                    Effect.provideService(SqlClient.SqlClient, sql),
                    Effect.catchTag('SchemaError', Effect.die),
                    Effect.flatMap(
                        Option.match({
                            onNone: () => Effect.void,
                            onSome: ({ needsAutoVacuum }) =>
                                sql`PRAGMA auto_vacuum = INCREMENTAL`.pipe(Effect.andThen(sql`VACUUM`), Effect.when(Effect.succeed(needsAutoVacuum)), Effect.andThen(sql`PRAGMA incremental_vacuum`), Effect.andThen(sql`PRAGMA synchronous = NORMAL`), Effect.andThen(sql`PRAGMA optimize = 0x10002`)),
                        }),
                    ),
                ),
            plan: Effect.fnUntraced(function* (sql: SqlClient.SqlClient, database: ReturnType<Database['define']>) {
                const [{ observed }, compiled] = yield* Effect.all([inspectCatalog(reserved).pipe(Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die), Effect.provideService(SqlClient.SqlClient, sql)), Reconciliation.compile(sql, ddl, database)], { concurrency: 'unbounded' });
                const resolved = compiled.diff(observed.tables.map(inspectTable));
                const populated = new Set(yield* resolved.populated);
                const quoted = (name: string) => sql`${sql(name)}`;
                const tables = resolved.matched.map((entry) => {
                    const dropping = new Set(entry.dropping.map(Struct.get('name')));
                    const existingNames = new Set([...entry.fields.map(({ definition }) => definition.column.name), ...entry.retained.map(Struct.get('name'))]);
                    const foreignKeys = entry.live.references.map((reference) => {
                        const parent = resolved.resolveTarget(reference.target);
                        return { ...reference, target: parent.name, columns: Array.map(reference.columns, entry.renamed), to: reference.to.map(parent.renamed) };
                    });
                    const declaredReferenceColumns = HashSet.fromIterable(entry.foreignKeys.map(Struct.get('columns')));
                    const liveKeys = HashSet.fromIterable(foreignKeys.map(Struct.pick(['target', 'columns', 'onDelete'])));
                    const needsRebuild =
                        entry.owned &&
                        (!entry.live.strict ||
                            entry.live.withoutRowid !== entry.declared.withoutRowid ||
                            (Array.isReadonlyArrayNonEmpty(entry.required) && !populated.has(entry.live.name)) ||
                            entry.foreignKeys.some((link) => !HashSet.has(liveKeys, Struct.pick(link, ['target', 'columns', 'onDelete']))) ||
                            foreignKeys.some(({ columns }) => columns.some((name) => dropping.has(name))) ||
                            Array.isReadonlyArrayNonEmpty(entry.severed) ||
                            (entry.live.name !== entry.declared.name && Option.isNone(entry.live.identity)) ||
                            [entry, ...entry.fields].some(({ recorded, identity }) => Option.exists(recorded, ({ origin, generation }) => !Equal.equals({ origin, generation }, identity))) ||
                            entry.fields.some(({ definition, liveRow, recordedDigest }) =>
                                Option.exists(
                                    liveRow,
                                    (row) =>
                                        (row.name !== definition.column.name && Option.isNone(row.identity)) ||
                                        (Option.isNone(definition.column.generated) && Option.exists(recordedDigest, Predicate.not(Equal.equals(definition.digest)))) ||
                                        (definition.column.retype && (differs(row, definition) || !Option.contains(recordedDigest, definition.digest))),
                                ),
                            ));
                    return { ...entry, foreignKeys, undeclaredReferences: foreignKeys.filter(({ columns }) => columns.every((name) => existingNames.has(name) && !dropping.has(name)) && !HashSet.has(declaredReferenceColumns, columns)), needsRebuild, objects: matchObjects(entry, observed.virtual) };
                });
                const positions = new Map(tables.map(({ declared }, index) => [declared.name, index]));
                const rebuildGraph = Graph.fromSnapshot({
                    type: 'directed',
                    nodes: tables.map((data, index) => ({ index, data })),
                    edges: tables.flatMap((entry, target) => entry.foreignKeys.flatMap(({ target: parent }) => Array.fromNullishOr(positions.get(parent)).map((source) => ({ source, target, data: undefined })))).map((edge, index) => ({ ...edge, index })),
                });
                const rebuiltSet = new Set(rebuildGraph.pipe(Graph.dfs({ start: Graph.findNodes(rebuildGraph, Struct.get('needsRebuild')) }), Graph.values));
                const [rebuilds, altered] = Array.partition(
                    tables,
                    Filter.fromPredicate((entry) => rebuiltSet.has(entry)),
                );
                const stagingByName = new Map(rebuilds.map(({ declared, staging }) => [declared.name, staging]));
                const stagingName = (name: string) => quoted(stagingByName.get(name) ?? name);
                const rebuildStatements = rebuilds.map((entry) => {
                    const storedColumns = entry.retained.filter(({ hidden }) => hidden === 0);
                    const copied = sql.csv(
                        [...(entry.live.withoutRowid || entry.declared.withoutRowid ? [] : ['rowid']), ...entry.fields.filter(({ definition, liveRow }) => Option.isNone(definition.column.generated) && Option.isSome(liveRow)).map(({ definition }) => definition.column.name), ...storedColumns.map(Struct.get('name'))].map(
                            quoted,
                        ),
                    );
                    const liveColumns = sql.csv([...(entry.live.withoutRowid ? [] : ['rowid']), ...entry.live.columns.map(({ name }) => entry.renamed(name))].map(quoted));
                    const elements = [
                        ...storedColumns.map(({ name, type, required, default: storedDefault, identity }) => {
                            const inline = Option.match(identity, { onNone: () => sql.literal(''), onSome: (recorded) => inlineComment(sql, name, recorded).inline });
                            return sql.join(' ', false)([sql`${sql(name)}${inline}`, Option.getOrElse(type, () => 'ANY'), ...(required ? ['NOT NULL'] : []), ...Option.toArray(storedDefault).map((value) => `DEFAULT ${value}`)]);
                        }),
                        ...entry.undeclaredReferences.map(({ columns, target, to, onDelete, onUpdate }) =>
                            sql.join(' ', false)(['FOREIGN KEY', sql`(${sql.csv(columns.map(quoted))})`, 'REFERENCES', stagingName(target), ...(Array.isReadonlyArrayNonEmpty(to) ? [sql`(${sql.csv(to.map(quoted))})`] : []), `ON UPDATE ${onUpdate} ON DELETE ${onDelete}`]),
                        ),
                    ];
                    return {
                        ...entry,
                        create: entry.create({ target: stagingName, elements, autoincrement: entry.live.autoincrement, claimed: entry }),
                        copy: sql`WITH live(${liveColumns}) AS (SELECT ${sql.literal(entry.live.withoutRowid ? '*' : '"rowid", *')} FROM ${entry.table}) INSERT INTO ${quoted(entry.staging)} (${copied}) SELECT ${copied} FROM live`,
                    };
                });
                const createObject = ({ virtual, attached, population }: DeclaredObject) => [...[...Option.toArray(virtual), ...attached.map(Struct.get('sql'))].map((definition) => sql.unsafe(definition)), ...population];
                const attach = ({ attached }: TableObject) => attached.map((object) => sql.unsafe(object.sql));
                const dropVirtual = ({ name, virtual }: TableObject) => (Option.isSome(virtual) ? [sql`DROP TABLE ${sql(name)}`] : []);
                const indexed = Array.isReadonlyArrayNonEmpty([...resolved.created.flatMap(declaredObjects), ...altered.flatMap(({ objects }) => objects.missing), ...rebuildStatements.flatMap(({ objects }) => [...objects.matched, ...objects.missing])]);
                return yield* resolved.plan({
                    findings: rebuilds.map(({ declared, retained }) => ({ table: declared.name, option: 'retired' as const, columns: retained.filter(({ hidden, constrained }) => hidden !== 0 || constrained).map(Struct.get('name')), detail: 'misses undeclared columns whose constraint a rebuild drops' })),
                    replaced: rebuilds.map(({ live }) => live.name),
                    populated: tables.filter(({ owned, required, live }) => Array.isReadonlyArrayNonEmpty(required) && (!owned || populated.has(live.name))).map(({ live }) => live.name),
                    runConcurrent: Effect.void,
                    drifted: ({ live }, { definition, liveRow }) => live.strict && Option.exists(liveRow, (row) => differs(row, definition)),
                    preamble: [],
                    prerequisites: Array.isReadonlyArrayNonEmpty(rebuilds) || Array.isReadonlyArrayNonEmpty(resolved.removed) ? [sql`PRAGMA defer_foreign_keys = on`] : [],
                    statements: [
                        ...resolved.removed
                            .map(searchName)
                            .filter((name) => Record.has(observed.virtual, name))
                            .map((name) => sql`DROP TABLE ${sql(name)}`),
                        ...resolved.created.flatMap((entry) => [entry.create(), ...declaredObjects(entry).flatMap((object) => createObject({ ...object, population: [] }))]),
                        ...altered.flatMap(({ table, objects, dropping, added }) => [
                            ...objects.obsolete.flatMap((object) => [...dropVirtual(object), ...object.attached.map(({ type, name }) => sql`DROP ${sql.literal(type.toUpperCase())} ${sql(name)}`)]),
                            ...dropping.map(({ name }) => sql`ALTER TABLE ${table} DROP COLUMN ${sql(name)}`),
                            ...added.map(({ text }) => sql`ALTER TABLE ${table} ADD COLUMN ${text}`),
                            ...objects.missing.flatMap(createObject),
                        ]),
                        ...rebuildStatements.map(Struct.get('create')),
                        ...Array.match(
                            rebuildStatements.filter(({ live }) => live.autoincrement),
                            {
                                onEmpty: Array.empty,
                                onNonEmpty: (autoincrementTables) => [
                                    sql`INSERT INTO sqlite_sequence (name, seq) SELECT m.value, s.seq FROM sqlite_sequence s JOIN json_each(${Formatter.formatJson(Record.fromIterableWith(autoincrementTables, ({ declared: { name }, staging }) => [name, staging]))}) m ON m.key = s.name`,
                                ],
                            },
                        ),
                        ...rebuildStatements.map(Struct.get('copy')),
                        ...rebuildStatements.map(({ table }) => sql`DROP TABLE ${table}`),
                        ...rebuildStatements.map(({ staging, table }) => sql`ALTER TABLE ${quoted(staging)} RENAME TO ${table}`),
                        ...rebuildStatements.flatMap(({ objects }) => [...objects.obsolete.flatMap(dropVirtual), ...objects.matched.flatMap(({ row }) => attach(row)), ...objects.missing.flatMap(createObject), ...objects.undeclared.flatMap(attach)]),
                        ...(indexed ? [sql`PRAGMA optimize`] : []),
                    ],
                    concurrent: [],
                    undeclared: {
                        indexes: tables.flatMap(({ objects }) => objects.undeclared.filter(({ kind }) => kind !== 'trigger').map(Struct.get('name'))),
                        references: tables.flatMap(({ declared, undeclaredReferences }) => undeclaredReferences.map(({ columns, target }) => ({ table: declared.name, columns, target }))),
                    },
                });
            }),
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sqliteDialect };
