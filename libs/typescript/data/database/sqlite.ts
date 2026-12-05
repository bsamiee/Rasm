import { Array, Effect, Equal, Filter, Formatter, Function, Graph, HashSet, Match, Option, Record, Result, Schema, Struct } from 'effect';
import { SqlClient, type SqlConnection, SqlSchema, Statement } from 'effect/sql';
import { type ColumnConstraint, parseStmt, type TableConstraint, tokenize, tokenName, traverse } from 'sqlite3-parser';
import type { Catalog } from '#/catalog';
import type { Column } from '#/column';
import type { Engine } from '#/engine';
import { ReconciliationError } from '#/error';
import { Reconciliation } from '#/reconciliation';
import { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteSnapshot = typeof ObservedSqlite.Type;
type ObservedSqliteTable = SqliteSnapshot['tables'][number];
interface SqliteDialectOptions {
    readonly reserved?: readonly string[];
    readonly open?: boolean;
    readonly streaming?: boolean;
    readonly transactional?: boolean;
    readonly batchAtomic?: boolean;
    readonly fulltext?: boolean;
}
interface InspectedColumn {
    readonly name: string;
    readonly type: Option.Option<string>;
    readonly required: boolean;
    readonly default: Option.Option<string>;
    readonly hidden: number;
    readonly identity: Option.Option<typeof Reconciliation.Identity.Type>;
    readonly constrained: boolean;
}
interface InspectedTable {
    readonly name: string;
    readonly strict: boolean;
    readonly withoutRowid: boolean;
    readonly sql: string;
    readonly autoincrement: boolean;
    readonly identity: Option.Option<typeof Reconciliation.Identity.Type>;
    readonly columns: readonly InspectedColumn[];
    readonly references: ObservedSqliteTable['references'];
    readonly indexes: ObservedSqliteTable['indexes'];
    readonly triggers: ObservedSqliteTable['triggers'];
}
type MatchedSqliteTable = Reconciliation<InspectedTable>['matched'][number];
type PlannedSqliteTable = ReturnType<typeof planTable>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const types = { text: 'TEXT', uuid: 'TEXT', json: 'TEXT', instant: 'TEXT', integer: 'INTEGER', decimal: 'TEXT', real: 'REAL', boolean: 'INTEGER', blob: 'BLOB' } as const satisfies Readonly<Record<Column['kind'], string>>;
const rowidAliases: ReadonlySet<string> = new Set(['rowid', 'oid', '_rowid_']);
const trigramLength = 3;

// --- [MODELS] --------------------------------------------------------------------------

const HighlightMap = Schema.fromJsonString(Schema.Record(Schema.String, Schema.NullOr(Schema.String)));
const AutoVacuum = Schema.Struct({ incremental: Schema.BooleanFromBit });
const SqliteTable = Schema.Struct({
    name: Schema.String,
    strict: Schema.BooleanFromBit,
    withoutRowid: Schema.BooleanFromBit,
    sql: Schema.String,
    columns: Schema.Array(Schema.Struct({ name: Schema.String, type: Schema.OptionFromNullOr(Schema.String), required: Schema.BooleanFromBit, default: Schema.OptionFromNullOr(Schema.String), hidden: Schema.Int })),
    references: Schema.Array(Schema.Struct({ target: Schema.String, onDelete: Table.ReferentialAction, onUpdate: Table.ReferentialAction, columns: Schema.NonEmptyArray(Schema.String), to: Schema.Array(Schema.String) })),
    indexes: Schema.Array(Schema.Struct({ name: Schema.String, sql: Schema.String, unique: Schema.BooleanFromBit, partial: Schema.BooleanFromBit, keys: Schema.Array(Schema.Struct({ name: Schema.NullOr(Schema.String), collation: Schema.String, descending: Schema.BooleanFromBit })) })),
    triggers: Schema.Array(Schema.Struct({ name: Schema.String, sql: Schema.String })),
});
const ObservedSqlite = Schema.Struct({
    tables: Schema.Array(SqliteTable),
    virtual: Schema.Array(Schema.Struct({ name: Schema.String, sql: Schema.String })),
});
const Observed = Schema.Struct({ observed: Schema.fromJsonString(ObservedSqlite) });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [QUERIES]

const readAutoVacuum = SqlSchema.findOne({
    Request: Schema.Void,
    Result: AutoVacuum,
    execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT auto_vacuum = 2 AS incremental FROM pragma_auto_vacuum`),
});
const observeSchema = SqlSchema.findOne({
    Request: Schema.Array(Schema.String),
    Result: Observed,
    execute: (reserved) =>
        SqlClient.SqlClient.use(
            (sql) => sql`WITH relations AS (SELECT l.name, l.type, l.strict, l.wr, m.sql FROM pragma_table_list l JOIN sqlite_schema m ON m.name = l.name WHERE l.schema = 'main' AND ${sql.and(['sqlite_*', ...reserved].map((pattern) => sql`l.name NOT GLOB ${pattern}`))})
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

// --- [SEARCH]

const decodeHighlights = Schema.decodeUnknownOption(HighlightMap);
const formatSearchHighlight = (sql: SqlClient.SqlClient, virtual: Statement.Identifier, searched: Array.NonEmptyReadonlyArray<Column>, marks: Option.Option<{ readonly open: string; readonly close: string }>, shortTrigram: boolean) => {
    if (Option.isNone(marks)) {
        return sql.literal('NULL');
    }
    const { open, close } = marks.value;
    const entries = searched.flatMap((entry, index) => [Reconciliation.literal(entry.name), shortTrigram ? sql`${virtual}.${sql(entry.name)}` : sql`highlight(${virtual}, ${sql.literal(index.toString())}, ${open}, ${close})`]);
    return sql.join('', false)(['json_object(', sql.csv(entries), ')']);
};
const highlightShortRows = (rows: readonly SqlConnection.Row[], alias: string, text: string, { open, close }: { readonly open: string; readonly close: string }): readonly SqlConnection.Row[] => {
    const matcher = new RegExp(RegExp.escape(text), 'giu');
    const markValue = (value: string | null) => (value === null ? null : value.replaceAll(matcher, (match) => `${open}${match}${close}`));
    return rows.map((row) => {
        const decoded = decodeHighlights(row[alias]);
        return Option.isNone(decoded) ? row : { ...row, [alias]: JSON.stringify(Record.map(decoded.value, markValue)) };
    });
};

// --- [INSPECTION]

const trailingIdentities = (source: string): ReadonlyMap<number, typeof Reconciliation.Identity.Type> => {
    const found = new Map<number, typeof Reconciliation.Identity.Type>();
    Iterator.from(tokenize(source, { emitTrivia: true }))
        .filter(({ type }) => tokenName(type) !== 'SPACE')
        .reduce((anchor, { type, text, span }) => {
            if (tokenName(type) !== 'COMMENT') {
                return span.offset + span.length;
            }
            const identity = text.startsWith('/*') ? Reconciliation.Identity.decode(text.slice(2, -2).trim()) : Option.none();
            if (Option.isSome(identity)) {
                found.set(anchor, identity.value);
            }
            return anchor;
        }, -1);
    return found;
};
const blockingColumnConstraint = Match.type<ColumnConstraint>().pipe(
    Match.discriminatorsExhaustive('type')({
        NotNullColumnConstraint: ({ conflictClause }) => conflictClause !== undefined,
        DefaultColumnConstraint: Function.constFalse,
        GeneratedColumnConstraint: Function.constFalse,
        PrimaryKeyColumnConstraint: Function.constTrue,
        UniqueColumnConstraint: Function.constTrue,
        CheckColumnConstraint: Function.constTrue,
        CollateColumnConstraint: Function.constTrue,
        DeferColumnConstraint: Function.constTrue,
        ForeignKeyColumnConstraint: Function.constTrue,
    }),
);
const referencedConstraintColumns = (constraint: TableConstraint): readonly string[] => {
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
    return Array.fromIterable(names);
};
const tableConstraintColumns = Match.type<TableConstraint>().pipe(
    Match.discriminatorsExhaustive('type')({
        PrimaryKeyTableConstraint: referencedConstraintColumns,
        UniqueTableConstraint: referencedConstraintColumns,
        CheckTableConstraint: referencedConstraintColumns,
        ForeignKeyTableConstraint: ({ columns, clause, deferClause }) => (deferClause !== undefined || clause.args.some(({ type }) => type === 'MatchRefArg') ? columns.map(({ colName }) => colName.text.toLowerCase()) : []),
    }),
);
const inspectTable = ({ columns, ...table }: ObservedSqliteTable): InspectedTable => {
    const parsed = parseStmt(table.sql);
    if (parsed.status !== 'ok' || parsed.root.type !== 'CreateTableStmt' || parsed.root.body.type !== 'ColumnsAndConstraintsCreateTableBody') {
        return { ...table, autoincrement: false, identity: Option.none(), columns: columns.map((column) => ({ ...column, identity: Option.none(), constrained: false })) };
    }
    const { tblName, body } = parsed.root;
    const identities = trailingIdentities(table.sql);
    const tableConstraints = body.constraints ?? [];
    const tableConstrained = new Set(tableConstraints.flatMap(({ constraint }) => tableConstraintColumns(constraint)));
    const columnConstraints = body.columns.flatMap(({ constraints }) => constraints);
    const autoincrement =
        columnConstraints.some(({ constraint }) => constraint.type === 'PrimaryKeyColumnConstraint' && constraint.autoIncrement) ||
        tableConstraints.some(({ constraint }) => constraint.type === 'PrimaryKeyTableConstraint' && constraint.autoIncrement);
    const parsedColumns = new Map(
        body.columns.map(({ colName, constraints }) => [
            colName.text.toLowerCase(),
            {
                identity: Option.fromUndefinedOr(identities.get(colName.span.offset + colName.span.length)),
                constrained: constraints.some(({ constraint }) => blockingColumnConstraint(constraint)),
            },
        ]),
    );
    return {
        ...table,
        autoincrement,
        identity: Option.fromUndefinedOr(identities.get(tblName.objName.span.offset + tblName.objName.span.length)),
        columns: columns.map((column) => {
            const normalized = column.name.toLowerCase();
            const inspected = parsedColumns.get(normalized);
            return { ...column, identity: inspected?.identity ?? Option.none(), constrained: (inspected?.constrained ?? false) || tableConstrained.has(normalized) };
        }),
    };
};

// --- [RECONCILE]

const indexFits = (entry: MatchedSqliteTable, row: ObservedSqliteTable['indexes'][number], index: { readonly declared: MatchedSqliteTable['ddl']['indexes'][number]['declared']; readonly created: Statement.Statement<object> }) => {
    if (Option.isNone(index.declared)) {
        return false;
    }
    const { keys, unique, include, where } = index.declared.value;
    const observedKeys = row.keys.map(({ name, collation, descending }) => ({ name: name === null ? name : entry.renamed(name), collation, descending }));
    const declaredKeys = [...keys.map(({ column, casefold }) => ({ name: column, collation: casefold ? 'NOCASE' : 'BINARY', descending: false })), ...(unique ? [] : include).map((name) => ({ name, collation: 'BINARY', descending: false }))];
    return row.unique === unique && row.partial === Array.isReadonlyArrayNonEmpty(where) && Equal.equals(observedKeys, declaredKeys) && (!row.partial || row.sql === index.created.compile(true)[0]);
};
const planTable = (resolved: Reconciliation<InspectedTable>, entry: MatchedSqliteTable, populated: readonly string[]) => {
    const dropping = new Set(entry.dropping.map(Struct.get('name')));
    const present = new Set([...entry.fields.map(({ definition }) => definition.column.name), ...entry.retained.map(Struct.get('name'))]);
    const foreignKeys = entry.live.references.map((reference) => {
        const parent = resolved.resolveTarget(reference.target);
        return { ...reference, target: parent.name, columns: Array.map(reference.columns, entry.renamed), to: reference.to.map(parent.renamed) };
    });
    const declaredReferenceColumns = HashSet.fromIterable(entry.ddl.foreignKeys.map(Struct.get('columns')));
    const wantedIndexes = entry.ddl.indexes.map((index) => ({ ...index, created: index.text([]), previousName: entry.previousIdentifier(index.parts) }));
    const declaredIndexes = new Map(wantedIndexes.map((index) => [index.name, index]));
    const priorIndexNames = new Set(wantedIndexes.filter(({ name, previousName }) => previousName !== name).map(Struct.get('previousName')));
    const [dropped, retained] = Array.partition(
        entry.live.indexes,
        Filter.fromPredicate((row) => {
            const declared = declaredIndexes.get(row.name);
            return entry.retiredIndexes.includes(row.name) || !new Set(row.keys.map(Struct.get('name'))).isDisjointFrom(dropping) || priorIndexNames.has(row.name) || (declared !== undefined && !indexFits(entry, row, declared));
        }),
    );
    const retainedIndexNames = new Set(retained.map(Struct.get('name')));
    const liveKeys = HashSet.fromIterable(foreignKeys.map(Struct.pick(['target', 'columns', 'onDelete'])));
    const needsRebuild =
        entry.owned &&
        (!entry.live.strict ||
            entry.live.withoutRowid !== entry.declared.withoutRowid ||
            (Array.isReadonlyArrayNonEmpty(entry.required) && !populated.includes(entry.live.name)) ||
            entry.ddl.foreignKeys.some((link) => !HashSet.has(liveKeys, Struct.pick(link, ['target', 'columns', 'onDelete']))) ||
            foreignKeys.some(({ columns }) => !new Set(columns).isDisjointFrom(dropping)) ||
            (entry.live.name !== entry.declared.name && Option.isNone(entry.live.identity)) ||
            entry.fields.some(({ definition, found }) => Option.exists(found, (liveColumn) => liveColumn.name !== definition.column.name && Option.isNone(liveColumn.identity))) ||
            entry.fields.some(({ definition, found, recordedDigest }) => definition.column.retype && Option.exists(found, ({ type, required, default: stored }) => !Option.contains(type, definition.type) || required === definition.column.nullable || !Equal.equals(stored, definition.defaultSql) || !Option.contains(recordedDigest, definition.digest))));
    return {
        ...entry,
        foreignKeys,
        undeclaredReferences: foreignKeys.filter(({ columns }) => new Set(columns).isSubsetOf(present) && !HashSet.has(declaredReferenceColumns, columns)),
        needsRebuild,
        dropped,
        indexes: wantedIndexes.map(Struct.get('created')),
        missing: wantedIndexes.filter(({ name }) => !retainedIndexNames.has(name)).map(Struct.get('created')),
        undeclared: retained.filter((row) => !declaredIndexes.has(row.name)),
    };
};
const collectRebuilds = (tables: readonly PlannedSqliteTable[]) => {
    const positions = new Map(tables.map(({ declared }, index) => [declared.name, index]));
    const edges = tables
        .flatMap((entry, target) =>
            Array.filterMap(entry.foreignKeys, (link) => {
                const source = positions.get(link.target);
                return source === undefined ? Result.failVoid : Result.succeed({ source, target, data: link });
            }),
        )
        .map((edge, index) => ({ ...edge, index }));
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: tables.map((data, index) => ({ index, data })), edges });
    const reached = new Set(Graph.values(Graph.dfs(graph, { start: Graph.findNodes(graph, Struct.get('needsRebuild')) })));
    return tables.filter((entry) => reached.has(entry));
};
const reconcileFulltext = (sql: SqlClient.SqlClient, allVirtual: SqliteSnapshot['virtual'], virtualSql: ReadonlyMap<string, string>, entry: PlannedSqliteTable, recreated: boolean) => {
    if (Option.isNone(entry.ddl.virtual)) {
        return { fresh: false, dropped: Array.empty<Statement.Statement<object>>(), created: Array.empty<Statement.Statement<object>>() };
    }
    const virtual = entry.ddl.virtual.value;
    const fresh = virtualSql.get(virtual.name) !== virtual.create.compile(true)[0];
    const stale = allVirtual.filter(({ name }) => (name === virtual.name && fresh) || (name === `${entry.live.name}_fts` && name !== virtual.name));
    const triggers = recreated ? [] : entry.live.triggers.filter(({ name }) => name.startsWith(`${entry.live.name}_fts_`) || name.startsWith(`${virtual.name}_`));
    const expected = new Map(virtual.triggers.map(({ name, create }) => [name, create.compile(true)[0]]));
    const currentNames = new Set(triggers.filter((row) => expected.get(row.name) === row.sql).map(Struct.get('name')));
    return {
        fresh,
        dropped: [...stale.map(({ name }) => sql`DROP TABLE ${sql(name)}`), ...triggers.filter(({ name }) => !currentNames.has(name)).map(({ name }) => sql`DROP TRIGGER ${sql(name)}`)],
        created: [...(fresh ? [virtual.create] : []), ...virtual.triggers.filter(({ name }) => !currentNames.has(name)).map(Struct.get('create')), ...(fresh ? [virtual.rebuild] : [])],
    };
};
const formatRetainedColumn = (sql: SqlClient.SqlClient, { name, type, required: needed, default: stored, identity }: InspectedColumn) => {
    const inlineComment = Option.match(identity, { onNone: () => sql.literal(''), onSome: (stamp) => sqliteComment(sql, name, stamp).inline });
    return sql.join(' ', false)([sql`${sql(name)}${inlineComment}`, Option.getOrElse(type, () => 'ANY'), ...(needed ? ['NOT NULL'] : []), ...Option.toArray(stored).map((value) => `DEFAULT ${value}`)]);
};
const formatRetainedReference = (sql: SqlClient.SqlClient, stagingName: (name: string) => string, { columns, target, to, onDelete, onUpdate }: PlannedSqliteTable['undeclaredReferences'][number]) => {
    const quoted = (name: string) => sql`${sql(name)}`;
    return sql.join(' ', false)(['FOREIGN KEY', sql`(${sql.csv(columns.map(quoted))})`, 'REFERENCES', quoted(stagingName(target)), ...Array.match(to, { onEmpty: () => [], onNonEmpty: (keys) => [sql`(${sql.csv(keys.map(quoted))})`] }), `ON UPDATE ${onUpdate} ON DELETE ${onDelete}`]);
};
const buildRebuild = (sql: SqlClient.SqlClient, entry: PlannedSqliteTable, allVirtual: SqliteSnapshot['virtual'], virtualSql: ReadonlyMap<string, string>, stagingName: (name: string) => string) => {
    const quoted = (name: string) => sql`${sql(name)}`;
    const kept = entry.retained.filter(({ hidden }) => hidden === 0);
    const copiedColumns = [...entry.fields.filter(({ definition, found }) => Option.isNone(definition.column.generated) && Option.isSome(found)).map(({ definition }) => definition.column.name), ...kept.map(Struct.get('name'))];
    const copied = sql.csv([...(entry.live.withoutRowid || entry.declared.withoutRowid ? [] : [quoted('rowid')]), ...copiedColumns.map(quoted)]);
    const observed = sql.csv([...(entry.live.withoutRowid ? [] : [quoted('rowid')]), ...entry.live.columns.map(({ name }) => quoted(entry.renamed(name)))]);
    const elements = [...kept.map((column) => formatRetainedColumn(sql, column)), ...entry.undeclaredReferences.map((reference) => formatRetainedReference(sql, stagingName, reference))];
    return {
        ...entry,
        search: reconcileFulltext(sql, allVirtual, virtualSql, entry, true),
        create: entry.ddl.create({ target: Function.flow(stagingName, quoted), elements, autoincrement: entry.live.autoincrement, claimed: entry }),
        copy: sql`WITH live(${observed}) AS (SELECT ${sql.literal(entry.live.withoutRowid ? '*' : '"rowid", *')} FROM ${entry.ddl.table}) INSERT INTO ${quoted(entry.ddl.staging)} (${copied}) SELECT ${copied} FROM live`,
    };
};
const reconcileSqlite = (live: SqliteSnapshot, sql: SqlClient.SqlClient, resolved: Reconciliation<InspectedTable>, populated: readonly string[]) => {
    const quoted = (name: string) => sql`${sql(name)}`;
    const tables = resolved.matched.map((entry) => planTable(resolved, entry, populated));
    const rebuilds = collectRebuilds(tables);
    const rebuiltSet = new Set(rebuilds);
    const stagingByName = new Map(rebuilds.map(({ declared, ddl }) => [declared.name, ddl.staging]));
    const stagingName = (name: string) => stagingByName.get(name) ?? name;
    const virtualSql = new Map(live.virtual.map(({ name, sql: definition }) => [name, definition]));
    const removedFts = new Set(resolved.removed.map((tableName) => `${tableName}_fts`));
    const rebuilding = rebuilds.map((entry) => buildRebuild(sql, entry, live.virtual, virtualSql, stagingName));
    const altered = tables.filter((entry) => !rebuiltSet.has(entry)).map((entry) => ({ ...entry, search: reconcileFulltext(sql, live.virtual, virtualSql, entry, false) }));
    const sequences = rebuilding.filter(({ live: row }) => row.autoincrement).map(({ declared: { name }, ddl }) => [name, ddl.staging] as const);
    const needsOptimize =
        resolved.created.some(({ ddl }) => Array.isReadonlyArrayNonEmpty(ddl.indexes) || Option.isSome(ddl.virtual)) ||
        altered.some(({ missing, search }) => Array.isReadonlyArrayNonEmpty(missing) || search.fresh) ||
        rebuilding.some(({ indexes, search }) => Array.isReadonlyArrayNonEmpty(indexes) || search.fresh);
    return resolved.plan({
        findings: rebuilds.flatMap((entry) => [
            ...ReconciliationError.unsupported(entry.declared.name, 'generated', entry.retained.filter(({ hidden }) => hidden !== 0).map(Struct.get('name'))),
            ...ReconciliationError.unsupported(entry.declared.name, 'retained', entry.retained.filter(({ hidden, constrained }) => hidden === 0 && constrained).map(Struct.get('name'))),
        ]),
        replaced: rebuilds.map(({ live: row }) => row.name),
        populated: tables.filter(({ owned, required, live: row }) => Array.isReadonlyArrayNonEmpty(required) && (!owned || populated.includes(row.name))).map(({ live: row }) => row.name),
        concurrently: Effect.void,
        drifted: ({ live: row }, { definition, found, recordedDigest }) =>
            row.strict && Option.exists(found, ({ type, required: needed, default: stored }) => !Option.contains(type, definition.type) || needed === definition.column.nullable || !Equal.equals(stored, definition.defaultSql) || (Option.isNone(definition.column.generated) && Option.exists(recordedDigest, (digest) => digest !== definition.digest))),
        preamble: [],
        opening: Array.isReadonlyArrayNonEmpty(rebuilds) || Array.isReadonlyArrayNonEmpty(resolved.removed) ? [sql`PRAGMA defer_foreign_keys = on`] : [],
        statements: [
            ...live.virtual.filter(({ name }) => removedFts.has(name)).map(({ name }) => sql`DROP TABLE ${sql(name)}`),
            ...resolved.created.flatMap(({ ddl }) => [ddl.create(), ...ddl.indexes.map(({ text }) => text([])), ...Option.match(ddl.virtual, { onNone: Array.empty, onSome: ({ create, triggers }) => [create, ...triggers.map(Struct.get('create'))] })]),
            ...altered.flatMap((entry) => [...entry.dropped.map(({ name }) => sql`DROP INDEX ${sql(name)}`), ...entry.search.dropped, ...entry.dropping.map(({ name }) => sql`ALTER TABLE ${entry.ddl.table} DROP COLUMN ${sql(name)}`), ...entry.added.map(({ text }) => sql`ALTER TABLE ${entry.ddl.table} ADD COLUMN ${text}`), ...entry.missing, ...entry.search.created]),
            ...rebuilding.map(Struct.get('create')),
            ...(Array.isReadonlyArrayNonEmpty(sequences) ? [sql`INSERT INTO sqlite_sequence (name, seq) SELECT m.value, s.seq FROM sqlite_sequence s JOIN json_each(${JSON.stringify(Object.fromEntries(sequences))}) m ON m.key = s.name`] : []),
            ...rebuilding.map(Struct.get('copy')),
            ...rebuilding.map(({ ddl }) => sql`DROP TABLE ${ddl.table}`),
            ...rebuilding.map(({ ddl }) => sql`ALTER TABLE ${quoted(ddl.staging)} RENAME TO ${ddl.table}`),
            ...rebuilding.flatMap((entry) => [...entry.indexes, ...entry.undeclared.map((index) => sql`${sql.literal(index.sql)}`), ...entry.live.triggers.filter(({ name }) => !(name.startsWith(`${entry.live.name}_fts_`) || name.startsWith(`${entry.declared.name}_fts_`))).map((trigger) => sql`${sql.literal(trigger.sql)}`), ...entry.search.dropped, ...entry.search.created]),
            ...(needsOptimize ? [sql`PRAGMA optimize`] : []),
        ],
        concurrent: [],
        undeclared: {
            indexes: tables.flatMap(({ undeclared }) => undeclared.map(Struct.get('name'))),
            references: tables.flatMap(({ declared, undeclaredReferences }) => undeclaredReferences.map(({ columns, target }) => ({ table: declared.name, columns, target }))),
        },
    });
};

// --- [DIALECT]

const sqliteComment = ((sql, _, identity) => ({ inline: sql.literal(` /* ${Formatter.formatJson(identity).replaceAll('*/', String.raw`*\/`)} */`) }) as const) satisfies Engine['Service']['comment'];
const sqliteSearch: NonNullable<NonNullable<Engine['Service']['rows']>['search']> = ({ sql, name: tableName, table, prefix, keys, projection, aliases }, { columns: searched, tokenizer }, text, pattern, marks, count) => {
    const virtual = sql(`${tableName}_fts`);
    const shortTrigram = Table.Tokenizer.$is('Trigram')(tokenizer) && Iterator.from(text).drop(trigramLength - 1).next().done === true;
    const terms = Table.Tokenizer.$match(tokenizer, { Trigram: () => [text], Words: () => text.trim().split(/\s+/u) })
        .map((term) => `"${term.replaceAll('"', '""')}"`)
        .join(' ');
    const marked = formatSearchHighlight(sql, virtual, searched, marks, shortTrigram);
    const filter = shortTrigram ? sql.or(searched.map(({ name }) => sql`${virtual}.${sql(name)} LIKE ${pattern} ESCAPE '\\'`)) : sql`${virtual} MATCH ${terms}`;
    const rank = shortTrigram ? sql.literal('0') : sql`-${virtual}."rank"`;
    const order = shortTrigram ? keys(prefix) : sql`${virtual}."rank", ${keys(prefix)}`;
    const statement = sql`SELECT ${projection(prefix)}, ${rank} AS ${aliases.rank}, ${marked} AS ${aliases.highlight} FROM ${virtual} JOIN ${table} ON ${table}."rowid" = ${virtual}."rowid" WHERE ${filter} ORDER BY ${order} LIMIT ${count}`;
    return shortTrigram && Option.isSome(marks) ? Effect.map(statement, (rows) => highlightShortRows(rows, aliases.highlight.value, text, marks.value)) : statement;
};
const sqliteRows: NonNullable<Engine['Service']['rows']> = {
    jsonField: (sql, field) => sql`e.value ->> ${sql.literal(Reconciliation.literal(`$."${field}"`))}`,
    element: (sql, { kind }, text) => (kind === 'blob' ? sql`unhex(${text})` : text),
    valueSource: (sql, body) => sql.join(' ', false)([sql`json_each(${body})`, 'e']),
    value: (sql, { kind, stringEncoded }, scalar) => {
        if (scalar === null) {
            return sql`${null}`;
        }
        if (kind === 'blob') {
            return sql`unhex(${scalar})`;
        }
        return kind === 'integer' && stringEncoded ? sql`CAST(${scalar} AS INTEGER)` : sql`${scalar}`;
    },
    streaming: false,
    mutable: true,
    offset: (sql, offset) => sql`LIMIT -1 OFFSET ${offset}`,
    rowSource: (sql, body) => sql.join(' ', false)([sqliteRows.valueSource(sql, body), 'WHERE true']),
    read: (sql, { name, stringEncoded }, scope) => (stringEncoded ? sql`CAST(${scope}${sql(name)} AS TEXT) AS ${sql(name)}` : sql`${scope}${sql(name)}`),
    upsert: ({ sql, atomic, table, prefix, order, onConflictDoNothing, element, keys, identity, insertInto, aliases }, body, set) => {
        const inserted = insertInto(body, sql`${identity}, ${sql.literal('1')} AS ${aliases.inserted}`, onConflictDoNothing);
        if (Array.isReadonlyArrayEmpty(set)) {
            return inserted;
        }
        const offered = sql.csv(set.map(element));
        const update = sql`UPDATE ${table} SET (${sql.csv(set.map(({ name }) => Statement.fragment([sql(name)])))}) = (${offered}) FROM ${sqliteRows.valueSource(sql, body)} WHERE (${keys(prefix)}) = (${order}) AND (${sql.csv(set.map(({ name }) => sql.join('', false)([prefix, Statement.fragment([sql(name)])])))}) IS DISTINCT FROM (${offered}) RETURNING ${identity}, ${sql.literal('0')} AS ${aliases.inserted}`;
        return Effect.map(atomic([inserted, update]), Array.flatten);
    },
    ensure: ({ sql, atomic, table, prefix, order, onConflictDoNothing, keys, projection, insertInto }, body) => {
        const found = sql`SELECT ${projection()} FROM ${table} WHERE (${keys()}) IN (SELECT ${order} FROM ${sqliteRows.valueSource(sql, body)}) ORDER BY ${keys(prefix)}`;
        return Effect.map(atomic([insertInto(body, projection(), onConflictDoNothing), found]), Array.lastNonEmpty);
    },
};
const sqliteFulltext: NonNullable<Engine['Service']['fulltext']> = (sql, tableName, { columns: searched, tokenizer }) => {
    const name = `${tableName}_fts`;
    const virtual = sql(name);
    const table = sql(tableName);
    const values = sql.csv(searched.map((entry) => sql`${sql(entry.name)}`));
    const row = (prefix: string) => sql.csv(searched.map((entry) => sql`${sql.literal(prefix)}.${sql(entry.name)}`));
    const inserted = sql`INSERT INTO ${virtual} ("rowid", ${values}) VALUES (NEW."rowid", ${row('NEW')});`;
    const deleted = sql`INSERT INTO ${virtual} (${virtual}, "rowid", ${values}) VALUES ('delete', OLD."rowid", ${row('OLD')});`;
    const trigger = (event: string, verb: string, body: Statement.Fragment) => {
        const triggerName = `${name}_${event}`;
        return { name: triggerName, create: sql`CREATE TRIGGER ${sql(triggerName)} AFTER ${sql.literal(verb)} ON ${table} BEGIN ${body} END` };
    };
    const spec = Table.Tokenizer.$match(tokenizer, { Trigram: () => 'trigram', Words: ({ tokenize: configured }) => configured });
    return {
        indexes: [],
        virtual: Option.some({
            name,
            create: sql`CREATE VIRTUAL TABLE ${virtual} USING fts5 (${values}, content = ${sql.literal(Reconciliation.literal(tableName))}, content_rowid = 'rowid', tokenize = ${sql.literal(Reconciliation.literal(spec))})`,
            triggers: [trigger('insert', 'INSERT', inserted), trigger('delete', 'DELETE', deleted), trigger('update', 'UPDATE', sql.join(' ', false)([deleted, inserted]))],
            rebuild: sql`INSERT INTO ${virtual} (${virtual}) VALUES ('rebuild')`,
        }),
    };
};
const sqliteDdl: Omit<Engine['Service'], 'names' | 'plan' | 'fulltext' | 'refusals' | 'rows'> = {
    type: ({ kind }) => types[kind],
    codePoints: (sql, subject) => sql`length(${subject})`,
    cased: (sql, subject, casing) => sql`${sql.literal(casing)}(${subject}) = ${subject}`,
    domain: (sql, subject, kind) =>
        Match.value(kind).pipe(
            Match.withReturnType<readonly Statement.Fragment[]>(),
            Match.literals({
                boolean: () => [sql`${subject} IN (0, 1)`],
                json: () => [sql`json_valid(${subject})`],
            }),
            Match.orElse(Array.empty<Statement.Fragment>),
        ),
    generatedExpression: (sql, { kind }, { from, jsonPath }) => sql.join(' ', false)([sql`${sql(from)}`, kind === 'json' ? '->' : '->>', Reconciliation.literal(jsonPath)]),
    generatedClause: (sql, expression) => sql.join(' ', false)(['AS', sql`(${expression})`, 'VIRTUAL']),
    constraint: (_, __, text) => text,
    casefold: (sql, name) => sql`${sql(name)} COLLATE NOCASE`,
    methods: ['btree'],
    covering: (sql, unique, include) => ({ keys: unique ? [] : include.map((name) => sql`${sql(name)}`), clause: [] }),
    suffix: (sql, { withoutRowid }) => sql.literal(withoutRowid ? ' STRICT, WITHOUT ROWID' : ' STRICT'),
    rename: (sql, from, to) => sql`ALTER TABLE ${sql(from)} RENAME TO ${to}`,
    comment: sqliteComment,
    transactional: true,
};
const sqliteRefusals = (supportsFulltext: boolean): Engine['Service']['refusals'] => ({ name: tableName, key, columns, indexes, search, withoutRowid }) => {
    const all = Object.values(columns);
    const unkeyed = supportsFulltext && Option.isSome(search) && (withoutRowid || !all.some(({ name, kind }) => kind === 'integer' && Equal.equals(key, [name])));
    const folded = new Set(indexes.flatMap(({ keys }) => keys.filter(Struct.get('casefold')).map(Struct.get('column'))));
    return [
        ...ReconciliationError.unsupported(tableName, 'reserved', all.filter(({ name }) => rowidAliases.has(name.toLowerCase())).map(Struct.get('name'))),
        ...(unkeyed ? ReconciliationError.unsupported(tableName, 'search', key) : []),
        ...ReconciliationError.unsupported(tableName, 'casefold', all.filter(({ name, ascii }) => !ascii && folded.has(name)).map(Struct.get('name'))),
    ];
};
const openSqlite: NonNullable<Engine['Service']['open']> = (sql) =>
    readAutoVacuum(undefined).pipe(
        Effect.provideService(SqlClient.SqlClient, sql),
        Effect.catchTags({ SchemaError: Effect.die, NoSuchElementError: Effect.die }),
        Effect.flatMap(({ incremental }) => (incremental ? Effect.void : Effect.andThen(sql`PRAGMA auto_vacuum = INCREMENTAL`, sql`VACUUM`))),
        Effect.andThen(sql`PRAGMA incremental_vacuum`),
        Effect.andThen(sql`PRAGMA synchronous = NORMAL`),
        Effect.andThen(sql`PRAGMA optimize = 0x10002`),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const sqliteDialect = (names: Engine['Service']['names'], options: SqliteDialectOptions = {}): Engine['Service'] => {
    const supportsFulltext = options.fulltext !== false;
    const reserved = options.reserved ?? [];
    const ddl: Omit<Engine['Service'], 'names' | 'plan'> = {
        ...sqliteDdl,
        ...(supportsFulltext ? { fulltext: sqliteFulltext } : {}),
        refusals: sqliteRefusals(supportsFulltext),
        transactional: options.transactional ?? true,
        ...(options.open === true ? { open: openSqlite } : {}),
        rows: {
            ...sqliteRows,
            streaming: options.streaming === true,
            ...(options.batchAtomic === true ? { batchAtomic: true } : {}),
            ...(supportsFulltext ? { search: sqliteSearch } : {}),
        },
    };
    return {
        ...ddl,
        names,
        plan: Effect.fnUntraced(function* (sql: SqlClient.SqlClient, catalog: Catalog) {
            const { observed: live } = yield* observeSchema(reserved).pipe(Effect.provideService(SqlClient.SqlClient, sql));
            const resolved = Reconciliation.diff(sql, ddl, catalog, yield* Reconciliation.ddl(sql, ddl, catalog), live.tables.map(inspectTable));
            return yield* reconcileSqlite(live, sql, resolved, yield* resolved.populated);
        }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sqliteDialect };
