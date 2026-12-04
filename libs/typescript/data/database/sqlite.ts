import { Array, Effect, Equal, Filter, Formatter, Function, Graph, HashSet, Match, Option, Record, Result, Schema, Struct } from 'effect';
import { SqlClient, type SqlConnection, SqlSchema, Statement } from 'effect/sql';
import { type ColumnConstraint, parseStmt, type TableConstraint, tokenize, tokenName, traverse } from 'sqlite3-parser';
import type { Catalog } from '#/catalog';
import type { Column } from '#/column';
import { Engine } from '#/engine';
import { ReconcileError } from '#/error';
import { Reconciliation } from '#/reconciliation';
import { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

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
    readonly references: Sqlite['tables'][number]['references'];
    readonly indexes: Sqlite['tables'][number]['indexes'];
    readonly triggers: Sqlite['tables'][number]['triggers'];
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
class Sqlite extends Schema.Class<Sqlite, { readonly brand: unique symbol }>('Sqlite')({
    tables: Schema.Array(SqliteTable),
    virtual: Schema.Array(Schema.Struct({ name: Schema.String, sql: Schema.String })),
}) {
    // --- [ROWS]

    static readonly rows: NonNullable<Engine['Service']['rows']> = {
        member: (sql, field) => sql`e.value ->> ${sql.literal(Reconciliation.literal(['$."', field, '"'].join('')))}`,
        element: (sql, { kind }, text) => (kind === 'blob' ? sql`unhex(${text})` : text),
        texts: (sql, body) => sql.join(' ', false)([sql`json_each(${body})`, 'e']),
        value: (sql, { kind, textual }, scalar) => {
            if (scalar === null) {
                return sql`${null}`;
            }
            if (kind === 'blob') {
                return sql`unhex(${scalar})`;
            }
            return kind === 'integer' && textual ? sql`CAST(${scalar} AS INTEGER)` : sql`${scalar}`;
        },
        streaming: false,
        offset: (sql, offset) => sql`LIMIT -1 OFFSET ${offset}`,
        insertion: (sql, body) => sql.join(' ', false)([Sqlite.rows.texts(sql, body), 'WHERE true']),
        read: (sql, { name, textual }, scope) => (textual ? sql`CAST(${scope}${sql(name)} AS TEXT) AS ${sql(name)}` : sql`${scope}${sql(name)}`),
        upsert: ({ sql, atomic, owner, prefix, order, ignore, element, keys, identity, insertInto, aliases }, body, set) => {
            const markInserted = (flag: 0 | 1) => sql`${sql.literal(flag.toString())} AS ${aliases.inserted}`;
            const update = sql`UPDATE ${owner} SET (${sql.csv(set.map(({ name }) => Statement.fragment([sql(name)])))}) = (${sql.csv(set.map(element))}) FROM ${Sqlite.rows.texts(sql, body)} WHERE (${keys(prefix)}) = (${order}) AND (${sql.csv(set.map(({ name }) => sql.join('', false)([prefix, Statement.fragment([sql(name)])])))}) IS DISTINCT FROM (${sql.csv(set.map(element))}) RETURNING ${identity}, ${markInserted(0)}`;
            return Effect.map(atomic([insertInto(body, sql`${identity}, ${markInserted(1)}`, ignore), ...(Array.isReadonlyArrayNonEmpty(set) ? [update] : [])]), Array.flatten);
        },
        ensure: ({ sql, atomic, owner, prefix, order, ignore, keys, reads, insertInto }, body) => {
            const found = sql`SELECT ${reads()} FROM ${owner} WHERE (${keys()}) IN (SELECT ${order} FROM ${Sqlite.rows.texts(sql, body)}) ORDER BY ${keys(prefix)}`;
            return Effect.map(atomic([insertInto(body, reads(), ignore), found]), Array.lastNonEmpty);
        },
        update: Engine.update,
        remove: Engine.remove,
        atomic: Engine.transaction,
        search: ({ sql, name: table, owner, prefix, keys, reads, aliases }, { columns: searched, tokenizer }, text, pattern, marks, count) => {
            const virtual = sql(`${table}_fts`);
            const shortTrigram = Table.Tokenizer.$is('Trigram')(tokenizer) && Array.fromIterable(text).length < trigramLength;
            const terms = Table.Tokenizer.$match(tokenizer, { Trigram: () => [text], Words: () => text.trim().split(/\s+/u) })
                .map((term) => `"${term.replaceAll('"', '""')}"`)
                .join(' ');
            const marked = formatSearchHighlight(sql, virtual, searched, marks, shortTrigram);
            const filter = shortTrigram ? sql.or(searched.map(({ name }) => sql`${virtual}.${sql(name)} LIKE ${pattern} ESCAPE '\\'`)) : sql`${virtual} MATCH ${terms}`;
            const rank = shortTrigram ? sql.literal('0') : sql`-${virtual}."rank"`;
            const order = shortTrigram ? keys(prefix) : sql`${virtual}."rank", ${keys(prefix)}`;
            const statement = sql`SELECT ${reads(prefix)}, ${rank} AS ${aliases.rank}, ${marked} AS ${aliases.highlight} FROM ${virtual} JOIN ${owner} ON ${owner}."rowid" = ${virtual}."rowid" WHERE ${filter} ORDER BY ${order} LIMIT ${count}`;
            return shortTrigram && Option.isSome(marks) ? Effect.map(statement, (rows) => highlightShortRows(rows, aliases.highlight.value, text, marks.value)) : statement;
        },
    };

    // --- [DDL]

    static readonly type: Engine['Service']['type'] = ({ kind }) => types[kind];
    static readonly codePoints: Engine['Service']['codePoints'] = (sql, subject) => sql`length(${subject})`;
    static readonly cased: Engine['Service']['cased'] = (sql, subject, casing) => sql`${sql.literal(casing)}(${subject}) = ${subject}`;
    static readonly domain: Engine['Service']['domain'] = (sql, subject, kind) =>
        Match.value(kind).pipe(
            Match.when('boolean', () => [sql`${subject} IN (0, 1)`]),
            Match.when('json', () => [sql`json_valid(${subject})`]),
            Match.orElse(() => []),
        );
    static readonly generatedExpression: Engine['Service']['generatedExpression'] = (sql, { kind }, { from, jsonPath }) => sql.join(' ', false)([sql`${sql(from)}`, kind === 'json' ? '->' : '->>', Reconciliation.literal(jsonPath)]);
    static readonly generatedClause: Engine['Service']['generatedClause'] = (sql, expression) => sql.join(' ', false)(['AS', sql`(${expression})`, 'VIRTUAL']);
    static readonly constraint: NonNullable<Engine['Service']['constraint']> = (_, __, text) => text;
    static readonly casefold: Engine['Service']['casefold'] = (sql, name) => sql`${sql(name)} COLLATE NOCASE`;
    static readonly methods: Engine['Service']['methods'] = ['btree'];
    static readonly covering: NonNullable<Engine['Service']['covering']> = (sql, unique, include) => ({ keys: unique ? [] : include.map((name) => sql`${sql(name)}`), clause: [] });
    static readonly suffix: NonNullable<Engine['Service']['suffix']> = (sql, { withoutRowid }) => sql.literal(withoutRowid ? ' STRICT, WITHOUT ROWID' : ' STRICT');
    static readonly rename: Engine['Service']['rename'] = (sql, from, to) => sql`ALTER TABLE ${sql(from)} RENAME TO ${to}`;
    static readonly fulltext: NonNullable<Engine['Service']['fulltext']> = (sql, owner, { columns: searched, tokenizer }) => {
        const name = `${owner}_fts`;
        const virtual = sql(name);
        const table = sql(owner);
        const values = sql.csv(searched.map((entry) => sql`${sql(entry.name)}`));
        const row = (prefix: string) => sql.csv(searched.map((entry) => sql`${sql.literal(prefix)}.${sql(entry.name)}`));
        const inserted = sql`INSERT INTO ${virtual} ("rowid", ${values}) VALUES (NEW."rowid", ${row('NEW')});`;
        const deleted = sql`INSERT INTO ${virtual} (${virtual}, "rowid", ${values}) VALUES ('delete', OLD."rowid", ${row('OLD')});`;
        const trigger = (event: string, verb: string, body: Statement.Fragment) => {
            const named = `${name}_${event}`;
            return { name: named, create: sql`CREATE TRIGGER ${sql(named)} AFTER ${sql.literal(verb)} ON ${table} BEGIN ${body} END` };
        };
        return {
            indexes: [],
            virtual: Option.some({
                name,
                create: sql`CREATE VIRTUAL TABLE ${virtual} USING fts5 (${values}, content = ${sql.literal(Reconciliation.literal(owner))}, content_rowid = 'rowid', tokenize = ${sql.literal(Reconciliation.literal(Table.Tokenizer.$match(tokenizer, { Trigram: () => 'trigram', Words: ({ tokenize: spec }) => spec })))})`,
                triggers: [trigger('insert', 'INSERT', inserted), trigger('delete', 'DELETE', deleted), trigger('update', 'UPDATE', sql.join(' ', false)([deleted, inserted]))],
                rebuild: sql`INSERT INTO ${virtual} (${virtual}) VALUES ('rebuild')`,
            }),
        };
    };
    static readonly comment = ((sql, _, identity) => ({ inline: sql.literal(` /* ${Formatter.formatJson(identity).replaceAll('*/', String.raw`*\/`)} */`) }) as const) satisfies Engine['Service']['comment'];

    // --- [RECONCILIATION]

    static readonly refusals: Engine['Service']['refusals'] = ({ name: owner, key, columns, indexes, search, withoutRowid }) => {
        const all = Object.values(columns);
        const unkeyed = Option.isSome(search) && (withoutRowid || !all.some(({ name, kind }) => kind === 'integer' && Equal.equals(key, [name])));
        const folded = new Set(indexes.flatMap(({ keys }) => keys.filter(Struct.get('casefold')).map(Struct.get('column'))));
        return [
            ...ReconcileError.unsupported(owner, 'reserved', all.filter(({ name }) => rowidAliases.has(name.toLowerCase())).map(Struct.get('name'))),
            ...(unkeyed ? ReconcileError.unsupported(owner, 'search', key) : []),
            ...ReconcileError.unsupported(owner, 'casefold', all.filter(({ name, ascii }) => !ascii && folded.has(name)).map(Struct.get('name'))),
        ];
    };
    static readonly open: NonNullable<Engine['Service']['open']> = (sql) =>
        readAutoVacuum(undefined).pipe(
            Effect.provideService(SqlClient.SqlClient, sql),
            Effect.catchTags({ SchemaError: Effect.die, NoSuchElementError: Effect.die }),
            Effect.flatMap(({ incremental }) => (incremental ? Effect.void : Effect.andThen(sql`PRAGMA auto_vacuum = INCREMENTAL`, sql`VACUUM`))),
            Effect.andThen(sql`PRAGMA incremental_vacuum`),
            Effect.andThen(sql`PRAGMA synchronous = NORMAL`),
            Effect.andThen(sql`PRAGMA optimize = 0x10002`),
        );
    static readonly execute: Engine['Service']['execute'] = Engine.transaction;
    static readonly transactional = true;
    static readonly plan = (reserved: readonly string[]): Engine['Service']['plan'] =>
        Effect.fnUntraced(function* (sql: SqlClient.SqlClient, catalog: Catalog) {
            const { observed: live } = yield* observeSchema(reserved).pipe(Effect.provideService(SqlClient.SqlClient, sql));
            const resolved = Reconciliation.diff(sql, Sqlite, catalog, yield* Reconciliation.ddl(sql, Sqlite, catalog), live.tables.map(inspectTable));
            const populated = yield* resolved.populated;
            return yield* live.#reconcile(sql, resolved, populated);
        });
    #reconcile(sql: SqlClient.SqlClient, resolved: Reconciliation<InspectedTable>, populated: readonly string[]) {
        const quoted = (name: string) => sql`${sql(name)}`;
        const tables = resolved.matched.map((entry) => planTable(resolved, entry, populated));
        const rebuilds = collectRebuilds(tables);
        const rebuiltSet = new Set(rebuilds);
        const stagingByName = new Map(rebuilds.map(({ declared, ddl }) => [declared.name, ddl.staging]));
        const temporary = (name: string) => stagingByName.get(name) ?? name;
        const virtualSql = Record.map(Record.fromIterableBy(this.virtual, Struct.get('name')), Struct.get('sql'));
        const rebuilding = rebuilds.map((entry) => buildRebuild(sql, entry, this.virtual, virtualSql, temporary));
        const altered = tables.filter((entry) => !rebuiltSet.has(entry)).map((entry) => ({ ...entry, search: reconcileFulltext(sql, this.virtual, virtualSql, entry, false) }));
        const sequences = rebuilding.filter(({ live }) => live.autoincrement).map(({ declared: { name }, ddl }) => [name, ddl.staging] as const);
        const needsOptimize =
            resolved.created.some(({ ddl: table }) => Array.isReadonlyArrayNonEmpty(table.indexes) || Option.isSome(table.virtual)) ||
            altered.some(({ missing, search }) => Array.isReadonlyArrayNonEmpty(missing) || search.fresh) ||
            rebuilding.some(({ indexes, search }) => Array.isReadonlyArrayNonEmpty(indexes) || search.fresh);
        return resolved.plan({
            findings: rebuilds.flatMap((entry) => [
                ...ReconcileError.unsupported(entry.declared.name, 'generated', entry.retained.filter(({ hidden }) => hidden !== 0).map(Struct.get('name'))),
                ...ReconcileError.unsupported(entry.declared.name, 'retained', entry.retained.filter(({ hidden, constrained }) => hidden === 0 && constrained).map(Struct.get('name'))),
            ]),
            replaced: rebuilds.map(({ live: row }) => row.name),
            populated: tables.filter(({ owned, required, live: row }) => Array.isReadonlyArrayNonEmpty(required) && (!owned || populated.includes(row.name))).map(({ live: row }) => row.name),
            concurrently: Effect.void,
            drifted: ({ live: row }, { definition, found, recordedDigest }) => {
                const digestChanged = Option.exists(recordedDigest, (digest) => digest !== definition.digest);
                return row.strict && Option.exists(found, ({ type, required: needed, default: stored }) => !Option.contains(type, definition.type) || needed === definition.column.nullable || !Equal.equals(stored, definition.defaultSql) || (Option.isNone(definition.column.generated) && digestChanged));
            },
            preamble: [],
            opening: Array.isReadonlyArrayNonEmpty(rebuilds) || Array.isReadonlyArrayNonEmpty(resolved.removed) ? [sql`PRAGMA defer_foreign_keys = on`] : [],
            statements: [
                ...this.virtual.filter(({ name }) => resolved.removed.some((owner) => name === `${owner}_fts`)).map(({ name }) => sql`DROP TABLE ${sql(name)}`),
                ...resolved.created.flatMap(({ ddl }) => [ddl.create(), ...ddl.indexes.map(({ text }) => text([])), ...Option.toArray(ddl.virtual).flatMap(({ create, triggers }) => [create, ...triggers.map(Struct.get('create'))])]),
                ...altered.flatMap((entry) => [
                    ...entry.dropped.map(({ name }) => sql`DROP INDEX ${sql(name)}`),
                    ...entry.search.dropped,
                    ...entry.dropping.map(({ name }) => sql`ALTER TABLE ${entry.ddl.table} DROP COLUMN ${sql(name)}`),
                    ...entry.added.map(({ text }) => sql`ALTER TABLE ${entry.ddl.table} ADD COLUMN ${text}`),
                    ...entry.missing,
                    ...entry.search.created,
                ]),
                ...rebuilding.map(Struct.get('create')),
                ...(Array.isReadonlyArrayNonEmpty(sequences) ? [sql`INSERT INTO sqlite_sequence (name, seq) SELECT m.value, s.seq FROM sqlite_sequence s JOIN json_each(${JSON.stringify(Object.fromEntries(sequences))}) m ON m.key = s.name`] : []),
                ...rebuilding.map(Struct.get('copy')),
                ...rebuilding.map(({ ddl: table }) => sql`DROP TABLE ${table.table}`),
                ...rebuilding.map(({ ddl: table }) => sql`ALTER TABLE ${quoted(table.staging)} RENAME TO ${table.table}`),
                ...rebuilding.flatMap((entry) => [
                    ...entry.indexes,
                    ...entry.undeclared.map((index) => sql`${sql.literal(index.sql)}`),
                    ...entry.live.triggers.filter(({ name }) => !(name.startsWith(`${entry.live.name}_fts_`) || name.startsWith(`${entry.declared.name}_fts_`))).map((trigger) => sql`${sql.literal(trigger.sql)}`),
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
    }
}
const Observed = Schema.Struct({ observed: Schema.fromJsonString(Sqlite) });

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

const formatSearchHighlight = (sql: SqlClient.SqlClient, virtual: Statement.Identifier, searched: Array.NonEmptyReadonlyArray<Column>, marks: Option.Option<{ readonly open: string; readonly close: string }>, shortTrigram: boolean) =>
    Option.match(marks, {
        onNone: () => sql.literal('NULL'),
        onSome: ({ open, close }) => sql.join('', false)(['json_object(', sql.csv(searched.flatMap((entry, index) => [Reconciliation.literal(entry.name), shortTrigram ? sql`${virtual}.${sql(entry.name)}` : sql`highlight(${virtual}, ${sql.literal(index.toString())}, ${open}, ${close})`])), ')']),
    });
const highlightShortRows = (rows: readonly SqlConnection.Row[], alias: string, text: string, { open, close }: { readonly open: string; readonly close: string }): readonly SqlConnection.Row[] => {
    const matcher = new RegExp(RegExp.escape(text), 'giu');
    const markValue = (value: string | null) => (value === null ? null : value.replaceAll(matcher, (match) => `${open}${match}${close}`));
    return rows.map((row) =>
        Option.match(Schema.decodeUnknownOption(HighlightMap)(row[alias]), {
            onNone: () => row,
            onSome: (fields) => ({ ...row, [alias]: JSON.stringify(Record.map(fields, markValue)) }),
        }),
    );
};

// --- [INSPECTION]

const trailingIdentities = (source: string): ReadonlyMap<number, typeof Reconciliation.Identity.Type> => {
    const tokens = Array.fromIterable(tokenize(source, { emitTrivia: true })).filter(({ type }) => tokenName(type) !== 'SPACE');
    const [, entries] = Array.mapAccum(tokens, -1, (anchor, { type, text, span }) => {
        if (tokenName(type) !== 'COMMENT') {
            return [span.offset + span.length, Option.none<readonly [number, typeof Reconciliation.Identity.Type]>()];
        }
        const identity = text.startsWith('/*') ? Schema.decodeOption(Reconciliation.Identity.json)(text.slice(2, -2).trim()) : Option.none();
        return [anchor, Option.map(identity, (decoded) => [anchor, decoded] as const)];
    });
    return new Map(Array.getSomes(entries));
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
const inspectTable = ({ columns, ...table }: Sqlite['tables'][number]): InspectedTable => {
    const parsed = parseStmt(table.sql);
    if (parsed.status !== 'ok' || parsed.root.type !== 'CreateTableStmt' || parsed.root.body.type !== 'ColumnsAndConstraintsCreateTableBody') {
        return { ...table, autoincrement: false, identity: Option.none(), columns: columns.map((column) => ({ ...column, identity: Option.none(), constrained: false })) };
    }
    const { tblName, body } = parsed.root;
    const identities = trailingIdentities(table.sql);
    const tableConstraints = body.constraints ?? [];
    const tableConstrained = new Set(tableConstraints.flatMap(({ constraint }) => tableConstraintColumns(constraint)));
    const autoincrement = body.columns.some(({ constraints }) => constraints.some(({ constraint }) => constraint.type === 'PrimaryKeyColumnConstraint' && constraint.autoIncrement)) || tableConstraints.some(({ constraint }) => constraint.type === 'PrimaryKeyTableConstraint' && constraint.autoIncrement);
    const parsedColumns = Record.fromIterableWith(body.columns, ({ colName, constraints }) => [
        colName.text.toLowerCase(),
        {
            identity: Option.fromUndefinedOr(identities.get(colName.span.offset + colName.span.length)),
            constrained: constraints.some(({ constraint }) => blockingColumnConstraint(constraint)),
        },
    ]);
    return {
        ...table,
        autoincrement,
        identity: Option.fromUndefinedOr(identities.get(tblName.objName.span.offset + tblName.objName.span.length)),
        columns: columns.map((column) => {
            const normalized = column.name.toLowerCase();
            const inspected = Record.get(parsedColumns, normalized);
            return { ...column, identity: Option.flatMap(inspected, Struct.get('identity')), constrained: Option.exists(inspected, Struct.get('constrained')) || tableConstrained.has(normalized) };
        }),
    };
};

// --- [RECONCILE]

const indexFits = (entry: MatchedSqliteTable, row: Sqlite['tables'][number]['indexes'][number], index: { readonly declared: MatchedSqliteTable['ddl']['indexes'][number]['declared']; readonly created: Statement.Statement<object> }) =>
    Option.exists(
        index.declared,
        ({ keys, unique, include, where }) =>
            row.unique === unique &&
            row.partial === Array.isReadonlyArrayNonEmpty(where) &&
            Equal.equals(
                row.keys.map(({ name, collation, descending }) => ({ name: name === null ? name : entry.renamed(name), collation, descending })),
                [...keys.map(({ column, casefold }) => ({ name: column, collation: casefold ? 'NOCASE' : 'BINARY', descending: false })), ...(unique ? [] : include).map((name) => ({ name, collation: 'BINARY', descending: false }))],
            ) &&
            (!row.partial || row.sql === index.created.compile(true)[0]),
    );
const planTable = (resolved: Reconciliation<InspectedTable>, entry: MatchedSqliteTable, populated: readonly string[]) => {
    const dropping = new Set(entry.dropping.map(Struct.get('name')));
    const present = new Set([...entry.fields.map(({ definition }) => definition.column.name), ...entry.retained.map(Struct.get('name'))]);
    const linked = entry.live.references.map((reference) => {
        const parent = resolved.resolveTarget(reference.target);
        return { ...reference, target: parent.name, columns: Array.map(reference.columns, entry.renamed), to: reference.to.map(parent.renamed) };
    });
    const links = HashSet.fromIterable(linked.map(Struct.pick(['target', 'columns', 'onDelete'])));
    const declaredColumns = HashSet.fromIterable(entry.ddl.links.map(Struct.get('columns')));
    const fields = Array.filterMap(entry.fields, ({ found, ...field }) => Result.map(Result.fromOption(found, Function.constVoid), (held) => ({ ...field, found: held })));
    const wanted = entry.ddl.indexes.map((index) => ({ ...index, created: index.text([]), prior: entry.prior(index.parts) }));
    const named = Map.groupBy(wanted, Struct.get('name'));
    const priors = new Set(wanted.filter(({ name, prior }) => prior !== name).map(Struct.get('prior')));
    const [dropped, retained] = Array.partition(
        entry.live.indexes,
        Filter.fromPredicate((row) => entry.retiredIndexes.includes(row.name) || !new Set(row.keys.map(Struct.get('name'))).isDisjointFrom(dropping) || priors.has(row.name) || (named.get(row.name) ?? []).some((index) => !indexFits(entry, row, index))),
    );
    const retainedIndexes = new Set(retained.map(Struct.get('name')));
    const rebuild =
        entry.owned &&
        (!entry.live.strict ||
            entry.live.withoutRowid !== entry.declared.withoutRowid ||
            (Array.isReadonlyArrayNonEmpty(entry.required) && !populated.includes(entry.live.name)) ||
            entry.ddl.links.some((link) => !HashSet.has(links, Struct.pick(link, ['target', 'columns', 'onDelete']))) ||
            linked.some(({ columns }) => !new Set(columns).isDisjointFrom(dropping)) ||
            (entry.live.name !== entry.declared.name && Option.isNone(entry.live.identity)) ||
            fields.some(({ definition, found }) => found.name !== definition.column.name && Option.isNone(found.identity)) ||
            fields.some(
                ({ definition, found: { type, required, default: stored }, recordedDigest }) => definition.column.retype && (!Option.contains(type, definition.type) || required === definition.column.nullable || !Equal.equals(stored, definition.defaultSql) || !Option.contains(recordedDigest, definition.digest)),
            ));
    return {
        ...entry,
        linked,
        undeclaredReferences: linked.filter(({ columns }) => new Set(columns).isSubsetOf(present) && !HashSet.has(declaredColumns, columns)),
        rebuild,
        dropped,
        indexes: wanted.map(Struct.get('created')),
        missing: wanted.filter(({ name }) => !retainedIndexes.has(name)).map(Struct.get('created')),
        undeclared: retained.filter((row) => !named.has(row.name)),
    };
};
const collectRebuilds = (tables: readonly PlannedSqliteTable[]) => {
    const positions = new Map(tables.map(({ declared }, index) => [declared.name, index]));
    const edges = tables
        .flatMap((entry, target) =>
            Array.filterMap(entry.linked, (link) => {
                const source = positions.get(link.target);
                return source === undefined ? Result.failVoid : Result.succeed({ source, target, data: link });
            }),
        )
        .map((edge, index) => ({ ...edge, index }));
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: tables.map((data, index) => ({ index, data })), edges });
    const reached = new Set(Graph.values(Graph.dfs(graph, { start: Graph.findNodes(graph, Struct.get('rebuild')) })));
    return tables.filter((entry) => reached.has(entry));
};
const reconcileFulltext = (sql: SqlClient.SqlClient, allVirtual: Sqlite['virtual'], virtualSql: Readonly<Record<string, string>>, entry: PlannedSqliteTable, recreated: boolean) =>
    Option.match(entry.ddl.virtual, {
        onNone: () => ({ fresh: false, dropped: Array.empty<Statement.Statement<object>>(), created: Array.empty<Statement.Statement<object>>() }),
        onSome: (virtual) => {
            const fresh = !Option.contains(Record.get(virtualSql, virtual.name), virtual.create.compile(true)[0]);
            const stale = allVirtual.filter(({ name }) => (name === virtual.name && fresh) || (name === `${entry.live.name}_fts` && name !== virtual.name));
            const triggers = recreated ? [] : entry.live.triggers.filter(({ name }) => name.startsWith(`${entry.live.name}_fts_`) || name.startsWith(`${virtual.name}_`));
            const expected = new Map(virtual.triggers.map(({ name, create }) => [name, create.compile(true)[0]]));
            const currentNames = new Set(triggers.filter((row) => expected.get(row.name) === row.sql).map(Struct.get('name')));
            return {
                fresh,
                dropped: [...stale.map(({ name }) => sql`DROP TABLE ${sql(name)}`), ...triggers.filter(({ name }) => !currentNames.has(name)).map(({ name }) => sql`DROP TRIGGER ${sql(name)}`)],
                created: [...(fresh ? [virtual.create] : []), ...virtual.triggers.filter(({ name }) => !currentNames.has(name)).map(Struct.get('create')), ...(fresh ? [virtual.rebuild] : [])],
            };
        },
    });
const formatRetainedColumn = (sql: SqlClient.SqlClient, { name, type, required: needed, default: stored, identity }: InspectedColumn) =>
    sql.join(' ', false)([sql`${sql(name)}${Option.match(identity, { onNone: () => sql.literal(''), onSome: (stamp) => Sqlite.comment(sql, name, stamp).inline })}`, Option.getOrElse(type, () => 'ANY'), ...(needed ? ['NOT NULL'] : []), ...Option.toArray(stored).map((value) => `DEFAULT ${value}`)]);
const formatRetainedReference = (sql: SqlClient.SqlClient, temporary: (name: string) => string, { columns, target, to, onDelete, onUpdate }: PlannedSqliteTable['undeclaredReferences'][number]) => {
    const quoted = (name: string) => sql`${sql(name)}`;
    return sql.join(' ', false)(['FOREIGN KEY', sql`(${sql.csv(columns.map(quoted))})`, 'REFERENCES', quoted(temporary(target)), ...Array.match(to, { onEmpty: () => [], onNonEmpty: (keys) => [sql`(${sql.csv(keys.map(quoted))})`] }), `ON UPDATE ${onUpdate} ON DELETE ${onDelete}`]);
};
const buildRebuild = (sql: SqlClient.SqlClient, entry: PlannedSqliteTable, allVirtual: Sqlite['virtual'], virtualSql: Readonly<Record<string, string>>, temporary: (name: string) => string) => {
    const quoted = (name: string) => sql`${sql(name)}`;
    const kept = entry.retained.filter(({ hidden }) => hidden === 0);
    const copiedColumns = [...entry.fields.filter(({ definition, found }) => Option.isNone(definition.column.generated) && Option.isSome(found)).map(({ definition }) => definition.column.name), ...kept.map(Struct.get('name'))];
    const copied = sql.csv([...(entry.live.withoutRowid || entry.declared.withoutRowid ? [] : [quoted('rowid')]), ...copiedColumns.map(quoted)]);
    const observed = sql.csv([...(entry.live.withoutRowid ? [] : [quoted('rowid')]), ...entry.live.columns.map(({ name }) => quoted(entry.renamed(name)))]);
    const elements = [...kept.map((column) => formatRetainedColumn(sql, column)), ...entry.undeclaredReferences.map((reference) => formatRetainedReference(sql, temporary, reference))];
    return {
        ...entry,
        search: reconcileFulltext(sql, allVirtual, virtualSql, entry, true),
        create: entry.ddl.create({ target: Function.flow(temporary, quoted), elements, autoincrement: entry.live.autoincrement, claimed: entry }),
        copy: sql`WITH live(${observed}) AS (SELECT ${sql.literal(entry.live.withoutRowid ? '*' : '"rowid", *')} FROM ${entry.ddl.table}) INSERT INTO ${quoted(entry.ddl.staging)} (${copied}) SELECT ${copied} FROM live`,
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sqlite };
