import { Array, Context, Duration, Effect, Equal, Exit, Filter, Formatter, Function, Hash, HashSet, Match, Option, Predicate, Record, Result, Schedule, Schema, Struct } from 'effect';
import { SqlClient, type SqlConnection, type SqlError, SqlSchema, type Statement } from 'effect/sql';
import type { Database } from '#/database';
import type { Column } from '#/schema/column';
import { ObjectIdentity } from '#/schema/object-identity';
import { Reconciliation } from '#/schema/reconciliation';
import { Table } from '#/schema/table';
import type { TableDefinition } from '#/schema/table-definition';
import { SqlDialect } from '#/sql-dialect';

// --- [VALUES] --------------------------------------------------------------------------

const trigram = { extension: 'pg_trgm', classes: { gin: 'gin_trgm_ops', gist: 'gist_trgm_ops' } } as const;
const confdeltype = { 'NO ACTION': 'a', RESTRICT: 'r', CASCADE: 'c', 'SET NULL': 'n', 'SET DEFAULT': 'd' } as const satisfies Record.ReadonlyRecord<TableDefinition['references'][number]['onDelete'], string>;
const privileges = { runtime: ['SELECT', 'INSERT', 'UPDATE', 'DELETE'], reader: ['SELECT'] } as const;
const lockSchedule = Schedule.min([Schedule.exponential('10 millis'), Schedule.spaced('1 second')]).pipe(Schedule.jittered);
const toColumnStorage = (type: string): ColumnStorage => ({ type, extract: '#>>', constant: (value) => Reconciliation.quoteLiteral(`${value}`), castText: (sql, text) => sql`(${text})::${sql.literal(type)}`, domain: Array.empty });
const finiteCheck: ColumnStorage['domain'] = (sql, subject) => [sql`${subject} NOT IN ('NaN', 'Infinity', '-Infinity')`];
const columnStorage = {
    text: toColumnStorage('text'),
    uuid: toColumnStorage('uuid'),
    json: { ...toColumnStorage('jsonb'), extract: '#>' },
    instant: { ...toColumnStorage('timestamptz(3)'), domain: (sql, subject) => [sql`isfinite(${subject})`] },
    integer: { ...toColumnStorage('bigint'), constant: String },
    decimal: { ...toColumnStorage('numeric'), domain: finiteCheck },
    real: { ...toColumnStorage('double precision'), constant: String, domain: finiteCheck },
    boolean: { ...toColumnStorage('boolean'), constant: (value) => `${value === 1}` },
    blob: { ...toColumnStorage('bytea'), castText: (sql, text) => sql`decode(${text}, 'hex')` },
} as const satisfies Record.ReadonlyRecord<Column['kind'], ColumnStorage>;
const defaultOpclasses = Record.map(columnStorage, () => Option.none());
const opclasses: Record.ReadonlyRecord<TableDefinition['indexes'][number]['method'], Partial<Record.ReadonlyRecord<Column['kind'], ReturnType<NonNullable<SqlDialect['Service']['ddl']['opclass']>>>>> = {
    btree: defaultOpclasses,
    gin: { text: Option.some({ name: trigram.classes.gin, extensions: [trigram.extension] }), json: Option.some({ name: 'jsonb_path_ops', extensions: [] }) },
    gist: { text: Option.some({ name: trigram.classes.gist, extensions: [trigram.extension] }) },
    brin: Struct.omit(defaultOpclasses, ['json', 'boolean']),
};

// --- [TYPES] ---------------------------------------------------------------------------

interface ColumnStorage {
    readonly type: string;
    readonly extract: '#>' | '#>>';
    readonly constant: (value: string | number) => string;
    readonly castText: (sql: Statement.Constructor, text: Statement.Fragment) => Statement.Fragment;
    readonly domain: (sql: SqlClient.SqlClient, subject: Statement.Fragment) => readonly Statement.Fragment[];
}
type MatchedPgTable = Reconciliation<PgTable>['matched'][number];

const Environment = Schema.Struct({
    migrator: Schema.String,
    path: Schema.String,
    absent: Schema.Array(Schema.String),
    configurations: Schema.Struct({ name: Schema.String, configuration: Schema.String, configured: Schema.Boolean, drift: Schema.Array(Schema.Struct({ tokens: Schema.NonEmptyArray(Schema.String), dictionaries: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromNullOr) })) }).pipe(
        Schema.Array,
        Schema.fromJsonString,
    ),
});
class PgObject extends Schema.Class<PgObject, { readonly brand: unique symbol }>('PgObject')({ name: Schema.String, comment: Schema.OptionFromNullOr(Schema.String) }) {
    get identity() {
        return Option.flatMap(this.comment, ObjectIdentity.decode);
    }
}
class PgAttribute extends PgObject.extend<PgAttribute>('PgAttribute')({ type: Schema.String, textual: Schema.Boolean, expression: Schema.OptionFromNullOr(Schema.String), generated: Schema.OptionFromNullOr(Schema.Literals(['STORED', 'VIRTUAL'])), required: Schema.Boolean, sources: Schema.Array(Schema.String) }) {
    bothGenerated(desired: PgAttribute) {
        return Option.isSome(this.generated) && Option.isSome(desired.generated);
    }
    hasSameShape(desired: PgAttribute) {
        return this.type === desired.type && this.required === desired.required && Equal.equals(this.generated, desired.generated);
    }
    get definition() {
        return [this.type, ...(this.required ? ['NOT NULL'] : []), ...Option.toArray(this.expression).map((text) => Option.match(this.generated, { onNone: () => `DEFAULT ${text}`, onSome: (storage) => `GENERATED ALWAYS AS (${text}) ${storage}` }))].join(' ');
    }
}
class PgTable extends PgObject.extend<PgTable>('PgTable')({
    rls: Schema.Boolean,
    force: Schema.Boolean,
    grants: Schema.Record(Schema.String, Schema.Array(Schema.String)),
    columns: Schema.Array(PgAttribute),
    checks: Schema.Array(Schema.Struct({ name: Schema.String, definition: Schema.String, tree: Schema.String, columns: Schema.Array(Schema.String) })),
    references: Schema.Array(Schema.Struct({ name: Schema.String, columns: Schema.NonEmptyArray(Schema.String), target: Schema.String, to: Schema.Array(Schema.String), onDelete: Schema.Literals(Record.values(confdeltype)).transform(Record.keys(confdeltype)) })),
    constraints: Schema.Array(Schema.String),
    unsettled: Schema.Array(Schema.Struct({ name: Schema.String, columns: Schema.Array(Schema.String), required: Schema.Boolean, enforced: Schema.Boolean })),
    indexes: Schema.Array(
        Schema.Struct({
            name: Schema.String,
            oid: Schema.Int,
            valid: Schema.Boolean,
            definition: Schema.String,
            columns: Schema.Array(Schema.String),
            shape: Schema.Struct({ unique: Schema.Boolean, method: Schema.String, width: Schema.Int, keys: Schema.Array(Schema.String), classes: Schema.Array(Schema.String), predicate: Schema.NullOr(Schema.String) }),
        }),
    ),
    policies: Schema.Array(Schema.Struct({ name: Schema.String, columns: Schema.Array(Schema.String), using: Schema.NullOr(Schema.String), check: Schema.NullOr(Schema.String), roles: Schema.Array(Schema.String) })),
}) {
    readonly #columnsByName = Record.fromIterableBy(this.columns, Struct.get('name'));
    column(name: string) {
        return Record.get(this.#columnsByName, name);
    }
    checksOf(column: string) {
        return HashSet.fromIterable(this.checks.filter(({ columns }) => Equal.equals(columns, [column])).map(Struct.get('tree')));
    }
    hasColumnDrift(live: PgAttribute, { definition }: MatchedPgTable['fields'][number]) {
        return Option.exists(this.column(definition.column.name), (desired) => !live.bothGenerated(desired) && (!live.hasSameShape(desired) || !Equal.equals(live.expression, desired.expression)));
    }
    hasCheckDrift(live: PgTable, { liveRow, definition, recordedDigest }: MatchedPgTable['fields'][number]) {
        return Option.match(recordedDigest, { onSome: (digest) => digest !== definition.digest, onNone: () => Option.exists(liveRow, ({ name }) => !Equal.equals(live.checksOf(name), this.checksOf(definition.column.name))) });
    }
}
const ObservedPg = Schema.Struct({ observed: Schema.fromJsonString(Schema.Struct({ tables: Schema.Array(PgTable), staged: Schema.Array(PgTable) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEnvironment = Schema.decodeUnknownEffect(Environment);
const decodeCatalog = Schema.decodeUnknownEffect(ObservedPg);

const identifier = (parts: readonly string[]) => {
    const name = parts.join('_');
    const suffix = `_${(Hash.string(name) >>> 0).toString(36)}`;
    const encoder = new TextEncoder();
    const buffer = new Uint8Array(63);
    return encoder.encodeInto(name, buffer).read === name.length ? name : `${name.slice(0, encoder.encodeInto(name, buffer.subarray(suffix.length)).read)}${suffix}`;
};

// --- [TEXT_SEARCH]

const textSearchConfig = ({ configuration, filters }: { readonly configuration: string; readonly filters: readonly string[] }) => identifier([configuration, ...filters]);
const textSearchDocument = (sql: SqlClient.SqlClient, { columns, tokenizer }: Option.Option.Value<TableDefinition['fulltext']>): Statement.Fragment => {
    const concatenation = sql.join(` || ' ' || `, false)(columns.map(({ name }) => sql`coalesce(${sql(name)}, '')`));
    return Table.Tokenizer.$is('Words')(tokenizer) ? sql`to_tsvector(${sql.literal(Reconciliation.quoteLiteral(textSearchConfig(tokenizer)))}, ${concatenation})` : concatenation;
};

// --- [RECONCILIATION]

const ignoreConnectionError = <A>(effect: Effect.Effect<A, SqlError.SqlError>) =>
    effect.pipe(
        Effect.catchReason('SqlError', 'ConnectionError', () => Effect.void),
        Effect.orDie,
    );
const runOnConnection = (connection: SqlConnection.Connection) => (statement: Statement.Statement<object>) => connection.executeUnprepared(...statement.compile(true), undefined);
const formatComment = (sql: SqlClient.SqlClient, { table, column }: { readonly table: Statement.Fragment; readonly column: Option.Option<string> }, text: Option.Option<string>) =>
    sql`COMMENT ON ${Option.match(column, { onNone: () => sql`TABLE ${table}`, onSome: (name) => sql`COLUMN ${table}.${sql(name)}` })} IS ${sql.literal(Option.match(text, { onNone: () => 'NULL', onSome: Reconciliation.quoteLiteral }))}`;
const formatIdentity = (sql: SqlClient.SqlClient, target: { readonly table: Statement.Fragment; readonly column: Option.Option<string>; readonly name: string }, { recorded, identity }: Pick<MatchedPgTable, 'recorded' | 'identity'>) => {
    const text = Option.liftPredicate(identity, (declared) => !Equal.equals(declared, { origin: target.name, generation: 0 })).pipe(Option.map(Formatter.formatJson));
    return Option.contains(recorded, identity) || (Option.isNone(text) && Option.isNone(recorded)) ? [] : [formatComment(sql, target, text)];
};
const acquireAdvisoryLock = (sql: SqlClient.SqlClient, run: (statement: Statement.Statement<object>) => Effect.Effect<readonly unknown[], SqlError.SqlError>) =>
    Effect.acquireRelease(Effect.repeat(run(sql`SELECT 1 WHERE pg_try_advisory_lock(hashtextextended(current_schema(), 0))`), { until: Array.isReadonlyArrayNonEmpty, schedule: lockSchedule }), () => ignoreConnectionError(run(sql`SELECT pg_advisory_unlock(hashtextextended(current_schema(), 0))`)));
const anonymousBlock = (sql: SqlClient.SqlClient, statements: readonly Statement.Statement<object>[]) => sql`DO ${sql.literal(Reconciliation.quoteLiteral(['BEGIN', ...statements.map((statement) => `${statement.compile(true)[0]};`), 'END'].join(' ')))}`;

// --- [QUERIES]

const readRole = SqlSchema.findOne({ Request: Schema.Void, Result: Schema.Struct({ role: Schema.String }), execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT current_user AS role`) });
const trigramNamespace = SqlSchema.findOne({
    Request: Schema.Void,
    Result: Schema.Struct({ namespace: Schema.String }),
    execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT quote_ident(n.nspname) AS namespace FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = ${trigram.extension}`),
});

// --- [DDL]

const formatConstraint: NonNullable<SqlDialect['Service']['ddl']['constraint']> = (sql, name, text) => sql`CONSTRAINT ${sql(name)} ${text}`;
const ddl: SqlDialect['Service']['ddl'] = {
    identifier,
    type: ({ kind }) => columnStorage[kind].type,
    constant: ({ kind }, value) => columnStorage[kind].constant(value),
    codePoints: (sql, subject) => sql`char_length(${subject})`,
    caseCheck: (sql, subject, casing) => sql`${sql.literal(casing)}(${subject}::text) = ${subject}::text`,
    domainChecks: (sql, subject, kind) => columnStorage[kind].domain(sql, subject),
    generatedExpression: (sql, { kind }, { from, path }) => sql`(${sql(from)} ${sql.literal(columnStorage[kind].extract)} ARRAY[${sql.literal(path.map(Reconciliation.quoteLiteral).join(', '))}])::${sql.literal(columnStorage[kind].type)}`,
    generatedClause: (sql, expression) => sql`GENERATED ALWAYS AS (${expression}) VIRTUAL`,
    constraint: formatConstraint,
    casefold: (sql, name) => sql`casefold(${sql(name)} COLLATE pg_unicode_fast)`,
    opclass: (method, kind) => opclasses[method][kind] ?? Option.none(),
    indexExpression: (sql, expression) => sql`(${expression})`,
    indexMethods: Struct.keys(opclasses),
    covering: (sql, { include }) => ({ keys: [], clause: Array.isReadonlyArrayNonEmpty(include) ? [sql`INCLUDE (${sql.csv(include.map((name) => sql`${sql(name)}`))})`] : [] }),
    rename: (sql, from, to) => sql`ALTER TABLE ${sql(from)} RENAME TO ${to}`,
    fulltext: (sql, tableName, fulltext) => {
        const name = identifier([tableName, 'search']);
        const body = textSearchDocument(sql, fulltext);
        const { key, extensions, configuration } = Table.Tokenizer.$match(fulltext.tokenizer, {
            Trigram: () => ({ key: sql`(${body}) ${sql.literal(trigram.classes.gin)}`, extensions: [trigram.extension], configuration: Option.none() }),
            Words: ({ configuration: base, filters }) => ({ key: body, extensions: Array.empty<string>(), configuration: Array.isReadonlyArrayNonEmpty(filters) ? Option.some({ name: textSearchConfig({ configuration: base, filters }), configuration: base, filters }) : Option.none() }),
        });
        return { indexes: [{ name, parts: ['search'], extensions, configuration, text: (modifiers, target) => sql`CREATE INDEX ${sql.join(' ', false)([...modifiers, sql`${sql(name)}`])} ON ${target === undefined ? sql`${sql(tableName)}` : target(tableName)} USING gin (${key})` }], virtual: Option.none() };
    },
    policy: (sql, tableName, { column, setting }) => {
        const policy = identifier([tableName, 'tenant']);
        const rule = sql`${sql(column.name)} = nullif(current_setting(${sql.literal(Reconciliation.quoteLiteral(setting))}, true), '')::${sql.literal(columnStorage[column.kind].type)}`;
        return { name: policy, parts: ['tenant'], text: (role, target) => sql`CREATE POLICY ${sql(policy)} ON ${target === undefined ? sql`${sql(tableName)}` : target(tableName)} TO ${role} USING (${rule}) WITH CHECK (${rule})` };
    },
    comment: (sql, name, identity) => ({ statements: (table, column) => formatIdentity(sql, { table, column, name }, { recorded: Option.none(), identity }) }),
    verify: (table) => [
        {
            option: 'indexes',
            columns: table.indexes.flatMap(({ keys, method }) => keys.filter(({ column, casefold }) => Option.exists(table.column(column), ({ kind }) => opclasses[method][casefold ? 'text' : kind] === undefined)).map(Struct.get('column'))),
            detail: 'hold a type their method has no operator class for',
        },
        { option: 'fields', columns: [table.name, ...table.columns.map(Struct.get('name'))].filter((label) => identifier([label]) !== label), detail: 'pass the 63 bytes PostgreSQL keeps of a name' },
    ],
};

// --- [ROWS]

const rowsOf = (sql: Statement.Constructor): SqlDialect['Service']['rows'] => ({
    streaming: true,
    castText: ({ kind }, text) => columnStorage[kind].castText(sql, text),
    read: ({ name, stringEncoded }, scope) => (stringEncoded ? sql`${scope}${sql(name)}::text AS ${sql(name)}` : sql`${scope}${sql(name)}`),
    extractField: ({ kind, name }) => columnStorage[kind].castText(sql, sql`e.value ->> ${sql.literal(Reconciliation.quoteLiteral(name))}`),
    valueSource: (body) => sql`jsonb_array_elements_text(${body}) e(value)`,
    rowSource: (body) => sql`jsonb_array_elements(${body}) e(value)`,
});
const writes: Omit<NonNullable<SqlDialect['Service']['writes']>, 'batched'> = {
    upsert: ({ sql, prefix, aliases, returnedKey, onConflict, insertInto }, body, updated) => {
        const previous = sql('#previous');
        const listed = (scope: Statement.Fragment) => sql.csv(updated.map((name) => sql`${scope}${sql(name)}`));
        const action = Array.isReadonlyArrayNonEmpty(updated) ? sql`DO UPDATE SET ${sql.csv(updated.map((name) => sql`${sql(name)} = excluded.${sql(name)}`))} WHERE (${listed(prefix)}) IS DISTINCT FROM (${listed(sql.literal('excluded.'))})` : 'DO NOTHING';
        return [insertInto(body, onConflict(action), sql`RETURNING WITH (OLD AS ${previous}) ${returnedKey}, ${previous} IS NULL AS ${aliases.inserted}`)];
    },
    ensure: ({ sql, keys, projection, onConflict, insertInto }, body) => {
        const outer = sql.literal('t.');
        return [sql`WITH held AS (${insertInto(body, onConflict('DO SELECT RETURNING *'))}) SELECT DISTINCT ON (${keys(outer)}) ${projection(outer)} FROM held t ORDER BY ${keys(outer)}`];
    },
};

const makeSearch = (trigramSchema: Effect.Effect<string, SqlError.SqlError, SqlClient.SqlClient>): NonNullable<SqlDialect['Service']['search']> =>
    Effect.fnUntraced(function* ({ sql, table, prefix, keys, projection, aliases }, { fulltext, text, pattern, marks, limit, filter: selected }) {
        const body = textSearchDocument(sql, fulltext);
        const { score, source, filter, highlight } = Table.Tokenizer.$match(fulltext.tokenizer, {
            Trigram: () => ({
                score: Effect.provideService(trigramSchema, SqlClient.SqlClient, sql).pipe(Effect.map((namespace) => sql`${sql.literal(namespace)}.word_similarity(${text}, ${body})`)),
                source: table,
                filter: sql`(${body}) ILIKE ${pattern} AND (${sql.or(fulltext.columns.map(({ name }) => sql`${sql(name)} ILIKE ${pattern}`))})`,
                highlight: (part: string, open: string, close: string) => sql`regexp_replace(${sql(part)}, ${`***=${text}`}, ${`${open.replaceAll('\\', String.raw`\\`)}\\&${close.replaceAll('\\', String.raw`\\`)}`}, 'gi')`,
            }),
            Words: (words) => {
                const dictionary = sql.literal(Reconciliation.quoteLiteral(textSearchConfig(words)));
                return {
                    score: Effect.succeed(sql`ts_rank(${body}, q)`),
                    source: sql`${table} CROSS JOIN plainto_tsquery(${dictionary}, ${text}) q`,
                    filter: sql`${body} @@ q`,
                    highlight: (part: string, open: string, close: string) => sql`ts_headline(${dictionary}, ${sql(part)}, q, ${`StartSel="${open.replaceAll('"', '""')}", StopSel="${close.replaceAll('"', '""')}", HighlightAll=true`})`,
                };
            },
        });
        const highlights = Option.match(marks, { onNone: () => sql.literal('NULL'), onSome: ({ open, close }) => sql`jsonb_build_object(${sql.csv(fulltext.columns.flatMap(({ name }) => [Reconciliation.quoteLiteral(name), highlight(name, open, close)]))})` });
        return yield* sql`SELECT ${projection()}, ${yield* score} AS ${aliases.rank}, ${highlights} AS ${aliases.highlight} FROM ${source} WHERE ${filter} AND ${selected} ORDER BY ${aliases.rank} DESC, ${keys(prefix)} LIMIT ${limit}`;
    });

// --- [DIALECT]

const postgresDialect = Effect.fnUntraced(function* (client: SqlClient.Base & { readonly config: { readonly transformQueryNames?: ((name: string) => string) | undefined } }, { batched, singleConnection }: { readonly batched: boolean; readonly singleConnection: boolean }) {
    const extension = yield* Effect.cachedWithTTL(trigramNamespace(undefined).pipe(Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die), Effect.map(Struct.get('namespace'))), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero));
    return Context.make(SqlDialect.withCapabilities<'writes' | 'search' | 'tenant'>(), {
        transformQueryNames: client.config.transformQueryNames ?? Function.identity,
        transactional: true,
        ddl,
        rows: rowsOf(client),
        writes: { ...writes, batched },
        plan: Effect.fnUntraced(function* (sql: SqlClient.SqlClient, database: ReturnType<Database['define']>, applicationRole: Option.Option<string>) {
            const compiled = yield* Reconciliation.compile(sql, ddl, database);
            const declaredIndexes = compiled.tables.flatMap(Struct.get('indexes'));
            const configurations = Function.pipe(
                Array.filterMap(declaredIndexes, Filter.fromPredicateOption(Struct.get('configuration'))),
                Array.dedupeWith((left, right) => left.name === right.name),
            );
            const required = Array.dedupe(declaredIndexes.flatMap(Struct.get('extensions')));
            const filters = Array.dedupe(configurations.flatMap(Struct.get('filters')));
            const timeouts = Option.match(database.timeouts, { onNone: () => [], onSome: ({ lock, transaction }) => Record.collect({ lock_timeout: lock, transaction_timeout: transaction }, (name, limit) => ({ name, value: Duration.toMillis(limit).toString() })) });
            const preamble = timeouts.map(({ name, value }) => sql`SET LOCAL ${sql.literal(name)} = ${sql.literal(value)}`);
            const environmentRows = yield* sql.batch([
                ...preamble,
                sql`SELECT set_config('search_path', concat_ws(', ', quote_ident(current_schema()),
        (SELECT string_agg(quote_ident(n.nspname), ', ' ORDER BY n.nspname) FROM pg_namespace n WHERE n.oid NOT IN (current_schema()::regnamespace, 'pg_catalog'::regnamespace)
            AND (EXISTS (SELECT 1 FROM pg_extension e WHERE e.extnamespace = n.oid AND e.extname = ANY(${required}::text[])) OR EXISTS (SELECT 1 FROM pg_ts_dict d WHERE d.dictnamespace = n.oid AND d.dictname = ANY(${filters}::text[])))), 'pg_temp'), true)`,
                sql`WITH maps AS (SELECT m.mapcfg, m.maptokentype, array_agg(m.mapdict::regdictionary::text ORDER BY m.mapseqno) AS dictionaries FROM pg_ts_config_map m GROUP BY m.mapcfg, m.maptokentype),
        declared AS (SELECT d.name, d.configuration::regconfig::oid AS base, (SELECT c.oid FROM pg_ts_config c WHERE c.cfgnamespace = current_schema()::regnamespace AND c.cfgname = d.name) AS live, array(SELECT quote_ident(f) FROM unnest(d.filters) f) AS filters FROM json_to_recordset(${Formatter.formatJson(configurations)}::json) d(name text, configuration text, filters text[])),
        tokens AS (SELECT d.name, t.tokid, t.alias, CASE WHEN b.dictionaries IS NOT NULL THEN d.filters || b.dictionaries END AS wanted, l.dictionaries AS now
            FROM declared d JOIN pg_ts_config c ON c.oid = d.base CROSS JOIN ts_token_type(c.cfgparser) t
            LEFT JOIN maps b ON (b.mapcfg, b.maptokentype) = (d.base, t.tokid) LEFT JOIN maps l ON (l.mapcfg, l.maptokentype) = (coalesce(d.live, d.base), t.tokid))
        SELECT current_user::text AS migrator, current_setting('search_path') AS path,
            array(SELECT a.name FROM (SELECT x FROM unnest(${required}::text[]) x WHERE NOT EXISTS (SELECT 1 FROM pg_extension e WHERE e.extname = x)
                UNION SELECT f FROM unnest(${filters}::text[]) f WHERE NOT EXISTS (SELECT 1 FROM pg_ts_dict d WHERE d.dictname = f) AND EXISTS (SELECT 1 FROM pg_available_extensions v WHERE v.name = f)) a(name) ORDER BY a.name) AS absent, array_to_json(array(SELECT json_build_object('name', d.name, 'configuration', d.base::regconfig::text, 'configured', d.live IS NOT NULL,
            'drift', array(SELECT json_build_object('tokens', array_agg(k.alias ORDER BY k.tokid), 'dictionaries', k.wanted) FROM tokens k WHERE k.name = d.name AND k.now IS DISTINCT FROM k.wanted GROUP BY k.wanted)) FROM declared d))::text AS configurations`,
            ]);
            const environment = yield* Option.flatMap(Array.last(environmentRows), Array.head).pipe(Effect.fromOption, Effect.flatMap(decodeEnvironment), Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die));
            const absent = new Set(environment.absent);
            const existing = new Set(environment.configurations.filter(Struct.get('configured')).map(Struct.get('name')));
            const role = Option.match(applicationRole, { onNone: () => sql.literal('PUBLIC'), onSome: (name) => sql`${sql(name)}` });
            const temporary = (name: string) => sql`pg_temp.${sql(name)}`;
            const [, catalogRows] = yield* sql.batch([
                anonymousBlock(sql, [
                    ...compiled.tables.map(({ create }) => sql`${create({ target: temporary, inline: Function.constFalse })} ON COMMIT DROP`),
                    ...declaredIndexes.filter(({ extensions, configuration }) => absent.isDisjointFrom(new Set(extensions)) && Option.match(configuration, { onNone: Function.constTrue, onSome: ({ name }) => existing.has(name) })).map(({ text }) => text([], temporary)),
                    ...Array.filterMap(compiled.tables, Filter.fromPredicateOption(Struct.get('policy'))).map(({ text }) => text(role, temporary)),
                ]),
                sql`WITH relations AS (SELECT c.oid, c.relname, c.relowner, c.relacl, c.relrowsecurity, c.relforcerowsecurity, c.relnamespace = pg_my_temp_schema() AS staged FROM pg_class c WHERE c.relnamespace IN (current_schema()::regnamespace, pg_my_temp_schema()) AND c.relkind = 'r'),
        constraints AS NOT MATERIALIZED (SELECT n.oid, n.conrelid, n.conname, n.contype, n.convalidated, n.conenforced, n.confrelid, n.confdeltype, n.conbin,
            array(SELECT a.attname::text FROM unnest(n.conkey) WITH ORDINALITY k(number, position) JOIN pg_attribute a ON (a.attrelid, a.attnum) = (n.conrelid, k.number) ORDER BY k.position) AS columns,
            array(SELECT a.attname::text FROM unnest(n.confkey) WITH ORDINALITY k(number, position) JOIN pg_attribute a ON (a.attrelid, a.attnum) = (n.confrelid, k.number) ORDER BY k.position) AS referenced
            FROM pg_constraint n),
        described AS (SELECT r.staged, json_build_object('name', r.relname, 'comment', obj_description(r.oid, 'pg_class'), 'rls', r.relrowsecurity, 'force', r.relforcerowsecurity,
            'grants', coalesce((SELECT json_object_agg(g.grantee, g.held) FROM (SELECT o.rolname AS grantee, array_agg(a.privilege_type::text) AS held FROM aclexplode(r.relacl) a JOIN pg_roles o ON o.oid = a.grantee WHERE a.grantee <> r.relowner GROUP BY o.rolname) g), '{}'::json),
            'columns', array(SELECT json_build_object('name', a.attname, 'comment', col_description(a.attrelid, a.attnum), 'type', format_type(a.atttypid, a.atttypmod), 'textual', t.typcategory = 'S', 'expression', pg_get_expr(d.adbin, d.adrelid), 'generated', CASE a.attgenerated WHEN 's' THEN 'STORED' WHEN 'v' THEN 'VIRTUAL' END,
                'required', EXISTS (SELECT 1 FROM pg_constraint n WHERE n.conrelid = a.attrelid AND n.contype = 'n' AND n.conkey = ARRAY[a.attnum] AND n.convalidated),
                'sources', array(SELECT s.attname::text FROM pg_depend p JOIN pg_attribute s ON (s.attrelid, s.attnum) = (p.refobjid, p.refobjsubid) WHERE p.classid = 'pg_attrdef'::regclass AND p.objid = d.oid AND p.refobjsubid > 0 AND s.attnum <> a.attnum))
                FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid LEFT JOIN pg_attrdef d ON (d.adrelid, d.adnum) = (a.attrelid, a.attnum) WHERE a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum),
            'checks', array(SELECT json_build_object('name', n.conname, 'definition', pg_get_constraintdef(n.oid, true), 'tree', regexp_replace(n.conbin::text, '[{]VAR [^}]*[}]', '{VAR}', 'g'), 'columns', n.columns) FROM constraints n WHERE n.conrelid = r.oid AND n.contype = 'c'),
            'references', array(SELECT json_build_object('name', n.conname, 'columns', n.columns, 'target', t.relname, 'to', n.referenced, 'onDelete', n.confdeltype::text) FROM constraints n JOIN pg_class t ON t.oid = n.confrelid WHERE n.conrelid = r.oid AND n.contype = 'f'),
            'constraints', array(SELECT n.conname::text FROM constraints n WHERE n.conrelid = r.oid),
            'unsettled', array(SELECT json_build_object('name', n.conname, 'columns', n.columns, 'required', n.contype = 'n', 'enforced', n.conenforced) FROM constraints n WHERE n.conrelid = r.oid AND NOT (n.conenforced AND n.convalidated)),
            'indexes', array(SELECT json_build_object('name', i.relname, 'oid', x.indexrelid::bigint, 'valid', x.indisvalid, 'definition', pg_get_indexdef(x.indexrelid),
                'columns', array(SELECT a.attname::text FROM pg_depend p JOIN pg_attribute a ON (a.attrelid, a.attnum) = (p.refobjid, p.refobjsubid) WHERE p.objid = x.indexrelid AND p.classid = 'pg_class'::regclass AND p.refobjsubid > 0),
                'shape', json_build_object('unique', x.indisunique, 'method', am.amname, 'width', x.indnkeyatts, 'predicate', pg_get_expr(x.indpred, x.indrelid, true),
                    'keys', array(SELECT coalesce(a.attname::text, pg_get_indexdef(x.indexrelid, k, true)) FROM generate_series(1, x.indnatts) k LEFT JOIN pg_attribute a ON a.attrelid = x.indrelid AND a.attnum = x.indkey[k - 1] ORDER BY k),
                    'classes', array(SELECT o.opcname::text FROM unnest(x.indclass) WITH ORDINALITY u(oid, position) JOIN pg_opclass o ON o.oid = u.oid ORDER BY u.position)))
                FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid JOIN pg_am am ON am.oid = i.relam WHERE x.indrelid = r.oid AND pg_get_indexdef(x.indexrelid) IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = x.indexrelid AND k.conrelid = x.indrelid)),
            'policies', array(SELECT json_build_object('name', p.polname,
                'columns', array(SELECT DISTINCT a.attname::text FROM pg_depend d JOIN pg_attribute a ON (a.attrelid, a.attnum) = (d.refobjid, d.refobjsubid) WHERE d.classid = 'pg_policy'::regclass AND d.objid = p.oid AND d.refobjsubid > 0), 'using', pg_get_expr(p.polqual, p.polrelid, true), 'check', pg_get_expr(p.polwithcheck, p.polrelid, true), 'roles', p.polroles::regrole[]::text[]) FROM pg_policy p WHERE p.polrelid = r.oid)) AS relation
            FROM relations r)
        SELECT json_build_object('tables', array(SELECT d.relation FROM described d WHERE NOT d.staged), 'staged', array(SELECT d.relation FROM described d WHERE d.staged))::text AS observed`,
            ]);
            const observed = yield* Array.head(catalogRows).pipe(Effect.fromOption, Effect.flatMap(decodeCatalog), Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die), Effect.map(Struct.get('observed')));
            const resolved = compiled.diff(observed.tables);
            const populated = yield* resolved.populated;
            const grantees = Record.toEntries({ runtime: applicationRole, reader: database.readerRole }).flatMap(([kind, selected]) =>
                Option.toArray(selected)
                    .filter((name) => name !== environment.migrator)
                    .map((grantee) => ({ grantee, privileges: privileges[kind] })),
            );
            const driftedConfigurations = new Set(environment.configurations.filter(({ drift }) => Array.isReadonlyArrayNonEmpty(drift)).map(Struct.get('name')));
            const accessControl = (
                table: Statement.Fragment,
                live: Pick<PgTable, 'grants' | 'rls' | 'force'>,
                { missing, renames, enforced }: { readonly missing: readonly Option.Option.Value<MatchedPgTable['policy']>[]; readonly renames: ReturnType<MatchedPgTable['align']>['renames']; readonly enforced: Option.Option<boolean> },
            ) => [
                ...Array.filterMap(grantees, (grant) => {
                    const ungranted = Array.difference(grant.privileges, Option.getOrElse(Record.get(live.grants, grant.grantee), Array.empty<string>));
                    return Array.isReadonlyArrayNonEmpty(ungranted) ? Result.succeed(sql`GRANT ${sql.literal(ungranted.join(', '))} ON ${table} TO ${sql(grant.grantee)}`) : Result.failVoid;
                }),
                ...Option.toArray(enforced).flatMap((on) => [...(live.rls === on ? [] : [sql`ALTER TABLE ${table} ${sql.literal(on ? 'ENABLE' : 'DISABLE')} ROW LEVEL SECURITY`]), ...(live.force === on ? [] : [sql`ALTER TABLE ${table} ${sql.literal(on ? 'FORCE' : 'NO FORCE')} ROW LEVEL SECURITY`])]),
                ...renames.map(({ from, to }) => sql`ALTER POLICY ${sql(from)} ON ${table} RENAME TO ${sql(to)}`),
                ...missing.map(({ text }) => text(role)),
            ];
            const staged = Record.fromIterableBy(observed.staged, Struct.get('name'));
            const comparedTables = Array.filterMap(
                resolved.matched,
                Filter.fromPredicateOption((entry) =>
                    Option.map(Record.get(staged, entry.declared.name), (desired) => {
                        const { live, fields } = entry;
                        const located = entry.owned ? fields.flatMap((field) => Option.toArray(Option.zipWith(desired.column(field.definition.column.name), field.liveRow, (desiredColumn, liveColumn) => ({ ...field, desiredColumn, liveColumn })))) : [];
                        const [generatedColumns, comparedColumns] = Array.partition(
                            located,
                            Filter.fromPredicate(({ desiredColumn, liveColumn }) => liveColumn.bothGenerated(desiredColumn)),
                        );
                        const retyped = comparedColumns.filter((field) => field.definition.column.retype || (field.owned && desired.hasCheckDrift(live, field)));
                        const typeChanges = retyped.filter(({ desiredColumn, liveColumn }) => liveColumn.type !== desiredColumn.type);
                        const reads = (columns: readonly string[], names: ReadonlySet<string>) => columns.some((name) => names.has(entry.renamed(name)));
                        return {
                            ...entry,
                            desired,
                            generatedColumns,
                            retyped,
                            typeChanges,
                            typeChangeNames: new Set(typeChanges.map(({ definition }) => definition.column.name)),
                            mistypedNames: new Set(fields.filter(({ definition, liveRow }) => Option.exists(Option.all([desired.column(definition.column.name), liveRow]), ([target, row]) => target.type !== row.type)).map(({ definition }) => definition.column.name)),
                            droppedNames: new Set(entry.dropping.map(Struct.get('name'))),
                            reads,
                        };
                    }),
                ),
            );
            const typeChangesByTable = new Map(comparedTables.map(({ declared, typeChangeNames }) => [declared.name, typeChangeNames]));
            const altered = comparedTables.map((entry) => {
                const { declared, table, live, fields, desired, generatedColumns, retyped, typeChanges, typeChangeNames, mistypedNames, droppedNames, reads } = entry;
                const former = sql`${sql(live.name)}`;
                const severed = ({ columns }: { readonly columns: readonly string[] }) => reads(columns, droppedNames);
                const retyping = new Set(retyped.map(({ definition }) => definition.column.name));
                const constrained = (checked: PgTable['checks']) => checked.filter(({ columns }) => Predicate.isTupleOf(columns, 1) && retyping.has(columns[0]));
                const unmatched = Array.differenceWith((left: PgTable['checks'][number], right: PgTable['checks'][number]) => left.tree === right.tree && Equal.equals(left.columns, right.columns));
                const currentChecks = constrained(live.checks.map(Struct.evolve({ columns: Array.map(entry.renamed) })));
                const desiredChecks = constrained(desired.checks);
                const obsoleteChecks = unmatched(currentChecks, desiredChecks);
                const missingChecks = unmatched(desiredChecks, currentChecks);
                const obsoleteNames = new Set([...obsoleteChecks, ...live.checks.filter(severed)].map(Struct.get('name')));
                const checkMatches = entry.align(
                    entry.definitions.flatMap(({ column, check }) => Option.toArray(check).map((columnCheck) => ({ ...columnCheck, column: column.name }))),
                    live.checks,
                    { fits: ({ columns }, { column }) => Equal.equals(columns.map(entry.renamed), [column]), severed: ({ name }) => obsoleteNames.has(name) },
                );
                const referenceMatches = entry.align(entry.foreignKeys, live.references, {
                    fits: (row, link) => {
                        const target = resolved.resolveTarget(row.target);
                        return (
                            Equal.equals({ columns: Array.map(row.columns, entry.renamed), target: target.name, onDelete: row.onDelete }, Struct.pick(link, ['columns', 'target', 'onDelete'])) &&
                            !reads(row.columns, typeChangeNames) &&
                            !row.to.some((name) => typeChangesByTable.get(target.name)?.has(target.renamed(name)))
                        );
                    },
                    severed,
                });
                const desiredIndexes = Record.fromIterableBy(desired.indexes, Struct.get('name'));
                const indexes = entry.align(entry.indexes, live.indexes, {
                    fits: ({ valid, shape, columns }, index) =>
                        valid && Option.exists(Record.get(desiredIndexes, index.name), (target) => Equal.equals({ ...shape, keys: shape.keys.map(entry.renamed), classes: target.shape.method === 'btree' && reads(columns, mistypedNames) ? target.shape.classes : shape.classes }, target.shape)),
                    severed,
                });
                const [blocking, superseded] = Array.partition(
                    indexes.obsolete,
                    Filter.fromPredicate(({ name, columns }) => reads(columns, typeChangeNames) || reads(columns, droppedNames) || indexes.renames.some(({ to }) => to === name)),
                );
                const desiredPolicies = Record.fromIterableBy(desired.policies, Struct.get('name'));
                const policies = entry.align(Option.toArray(entry.policy), live.policies, { fits: (row, item) => Option.contains(Record.get(desiredPolicies, item.name), { ...row, name: item.name, columns: row.columns.map(entry.renamed) }) && !reads(row.columns, typeChangeNames), severed });
                const droppedConstraints = new Set(Iterator.concat(obsoleteNames, referenceMatches.obsolete.map(Struct.get('name'))));
                const labelNames = new Map([...checkMatches.matched, ...referenceMatches.matched].map(({ item, row }) => [row.name, item.name]));
                const unsettled = live.unsettled.filter((row) => !droppedConstraints.has(row.name) && !severed(row)).map((row) => ({ ...row, name: labelNames.get(row.name) ?? row.name, columns: row.columns.map(entry.renamed) }));
                const guarded = new Set(unsettled.filter(Struct.get('required')).flatMap(Struct.get('columns')));
                const declaredConstraints = new Set(labelNames.values());
                const [expressionChanges, recreatedColumns] = Array.partition(
                    generatedColumns,
                    Filter.fromPredicate(({ desiredColumn, liveColumn }) => liveColumn.hasSameShape(desiredColumn) && !reads(liveColumn.sources, typeChangeNames) && !reads(liveColumn.sources, droppedNames)),
                );
                const dependents = entry.retained.filter(({ generated, sources }) => Option.isSome(generated) && reads(sources, typeChangeNames));
                const dependentNames = new Set(dependents.map(Struct.get('name')));
                const added = [...entry.added.flatMap((definition) => Option.toArray(desired.column(definition.column.name)).map((row) => ({ row, definition }))), ...recreatedColumns.map(({ definition, desiredColumn }) => ({ row: desiredColumn, definition }))];
                const addedNames = new Set(added.map(({ definition }) => definition.column.name));
                const addedChecks = desired.checks.filter(({ columns }) => Array.isReadonlyArrayNonEmpty(columns) && new Set(columns).isSubsetOf(addedNames));
                const newlyRequired = retyped
                    .filter(({ definition, desiredColumn, liveColumn }) => desiredColumn.required && !liveColumn.required && !guarded.has(definition.column.name))
                    .flatMap(({ definition: { column } }) =>
                        Option.toArray(
                            Array.findFirst(
                                Array.makeBy(live.constraints.length + 1, (ordinal) => identifier([declared.name, column.name, 'not', `null${ordinal === 0 ? '' : ordinal}`])),
                                (name) => !live.constraints.includes(name),
                            ),
                        ).map((name) => ({ column: column.name, name })),
                    );
                const changes = retyped.flatMap(({ definition, desiredColumn, liveColumn }) => {
                    const column = sql(definition.column.name);
                    return [
                        ...(liveColumn.type === desiredColumn.type ? [] : [sql`ALTER COLUMN ${column} TYPE ${sql.literal(desiredColumn.type)} USING ${column}::${sql.literal(desiredColumn.type)}`]),
                        ...(Equal.equals(liveColumn.expression, desiredColumn.expression) || Option.isSome(desiredColumn.generated)
                            ? []
                            : [Option.match(desiredColumn.expression, { onNone: () => sql`ALTER COLUMN ${column} DROP DEFAULT`, onSome: (expression) => sql`ALTER COLUMN ${column} SET DEFAULT ${sql.literal(expression)}` })]),
                        ...(liveColumn.required && !desiredColumn.required ? [sql`ALTER COLUMN ${column} DROP NOT NULL`] : []),
                    ];
                });
                return {
                    stranded: dependents.filter(({ name, sources }) => sources.some((source) => entry.renamed(source) !== source) || (live.name !== declared.name && live.indexes.some(({ columns }) => columns.includes(name)))),
                    declared,
                    severing: [
                        ...[...referenceMatches.obsolete.map(Struct.get('name')), ...obsoleteNames].map((name) => sql`ALTER TABLE ${former} DROP CONSTRAINT ${sql(name)}`),
                        ...policies.obsolete.map(({ name }) => sql`DROP POLICY ${sql(name)} ON ${former}`),
                        ...blocking.map(({ name }) => sql`DROP INDEX ${sql(name)}`),
                    ],
                    renames: [...[...checkMatches.renames, ...referenceMatches.renames].map(({ from, to }) => sql`ALTER TABLE ${table} RENAME CONSTRAINT ${sql(from)} TO ${sql(to)}`), ...indexes.renames.map(({ from, to }) => sql`ALTER INDEX ${sql(from)} RENAME TO ${sql(to)}`)],
                    columns: [
                        ...[...recreatedColumns.map(({ definition }) => definition.column), ...dependents, ...entry.dropping].map(({ name }) => sql`ALTER TABLE ${table} DROP COLUMN ${sql(name)}`),
                        ...typeChanges
                            .filter(({ liveColumn }) => !liveColumn.textual)
                            .map(({ definition, desiredColumn, liveColumn }) =>
                                anonymousBlock(sql, [
                                    sql`IF EXISTS (SELECT 1 FROM ${table} WHERE (${sql(definition.column.name)}::${sql.literal(desiredColumn.type)})::${sql.literal(liveColumn.type)} IS DISTINCT FROM ${sql(definition.column.name)}) THEN RAISE EXCEPTION 'ALTER COLUMN %.% TYPE % changes stored values', ${sql.literal([declared.name, definition.column.name, desiredColumn.type].map(Reconciliation.quoteLiteral).join(', '))} USING ERRCODE = 'check_violation'; END IF`,
                                ]),
                            ),
                        ...(Array.isReadonlyArrayNonEmpty(changes) ? [sql`ALTER TABLE ${table} ${sql.csv(changes)}`] : []),
                        ...newlyRequired.map(({ column, name }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} NOT NULL ${sql(column)} NOT VALID`),
                        ...missingChecks.map(({ name, definition }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} ${sql.literal(definition)} NOT VALID`),
                        ...dependents.flatMap((row) => [sql`ALTER TABLE ${table} ADD COLUMN ${sql(row.name)} ${sql.literal(row.definition)}`, ...Option.toArray(row.comment).map((text) => formatComment(sql, { table, column: Option.some(row.name) }, Option.some(text)))]),
                        ...live.indexes.filter(({ columns }) => !dependentNames.isDisjointFrom(new Set(columns))).map(({ definition }) => sql`${sql.literal(definition)}`),
                        ...added.map(({ definition, row }) => sql`ALTER TABLE ${table} ADD COLUMN ${sql(definition.column.name)} ${sql.literal(row.definition)}`),
                        ...addedChecks.map(({ name, definition }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} ${sql.literal(definition)} NOT VALID`),
                        ...expressionChanges.flatMap(({ definition, desiredColumn, liveColumn }) =>
                            (Equal.equals(liveColumn.expression, desiredColumn.expression) ? [] : Option.toArray(desiredColumn.expression)).map((expression) => sql`ALTER TABLE ${table} ALTER COLUMN ${sql(definition.column.name)} SET EXPRESSION AS (${sql.literal(expression)})`),
                        ),
                    ],
                    attached: [
                        ...referenceMatches.missing.map(({ name, text }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} ${text} NOT VALID`),
                        ...accessControl(table, live, { ...policies, enforced: Option.isSome(entry.policy) || Array.isReadonlyArrayEmpty(policies.obsolete) || Array.isReadonlyArrayNonEmpty(policies.undeclared) ? Option.as(entry.policy, true) : Option.some(false) }),
                        ...formatIdentity(sql, { table, column: Option.none(), name: declared.name }, entry),
                        ...fields
                            .filter(({ definition, liveRow }) => Option.isSome(liveRow) && !addedNames.has(definition.column.name))
                            .flatMap(({ definition, recorded, declaredIdentity }) => formatIdentity(sql, { table, column: Option.some(definition.column.name), name: definition.column.name }, { recorded, identity: declaredIdentity })),
                        ...added.flatMap(({ definition }) => definition.comment.statements?.(table, Option.some(definition.column.name)) ?? []),
                    ],
                    concurrent: [
                        ...superseded.map(({ name, oid, valid }) => ({ statement: sql`DROP INDEX CONCURRENTLY IF EXISTS ${sql(name)}`, observed: [sql`SELECT 1 FROM pg_index x WHERE x.indexrelid = ${oid}::oid AND x.indisvalid = ${sql.literal(`${valid}`)}`] })),
                        ...[
                            ...indexes.missing.map(({ text }) => text(['CONCURRENTLY', 'IF NOT EXISTS'])),
                            ...indexes.matched.filter(({ item }) => Option.exists(item.configuration, ({ name }) => driftedConfigurations.has(name))).map(({ item }) => sql`REINDEX INDEX CONCURRENTLY ${sql(item.name)}`),
                            ...unsettled.filter(({ name, enforced }) => !enforced && declaredConstraints.has(name)).map(({ name }) => sql`ALTER TABLE ${table} ALTER CONSTRAINT ${sql(name)} ENFORCED`),
                            ...Array.dedupe([...unsettled.filter(Struct.get('enforced')), ...newlyRequired, ...missingChecks, ...addedChecks, ...referenceMatches.missing].map(Struct.get('name'))).map((name) => sql`ALTER TABLE ${table} VALIDATE CONSTRAINT ${sql(name)}`),
                        ].map((statement) => ({ statement, observed: [] })),
                    ],
                    undeclared: {
                        indexes: indexes.undeclared.map(Struct.get('name')),
                        policies: policies.undeclared.map(({ name }) => ({ table: declared.name, name })),
                        references: referenceMatches.undeclared.map(({ columns, target }) => ({ table: declared.name, columns: Array.map(columns, entry.renamed), target: resolved.resolveTarget(target).name })),
                    },
                };
            });
            const concurrent = altered.flatMap(Struct.get('concurrent'));
            return yield* resolved.plan({
                populated,
                preamble,
                findings: altered.map(({ declared, stranded }) => ({ table: declared.name, option: 'retired' as const, columns: stranded.map(Struct.get('name')), detail: 'misses undeclared generated columns whose source is renamed and retyped at once' })),
                replaced: [],
                drifted: ({ declared }, field) => Option.zipWith(Record.get(staged, declared.name), field.liveRow, (target, liveColumn) => target.hasColumnDrift(liveColumn, field)).pipe(Option.getOrElse(Function.constFalse)),
                prerequisites: [
                    ...environment.absent.map((name) => sql`CREATE EXTENSION IF NOT EXISTS ${sql(name)}`),
                    ...environment.configurations.filter(({ configured }) => !configured).map(({ name, configuration }) => sql`CREATE TEXT SEARCH CONFIGURATION ${sql(name)} (COPY = ${sql.literal(configuration)})`),
                    ...environment.configurations.flatMap(({ name, drift }) =>
                        drift.map(({ tokens, dictionaries }) => sql`ALTER TEXT SEARCH CONFIGURATION ${sql(name)} ${sql.literal(Option.match(dictionaries, { onSome: (values) => `ALTER MAPPING FOR ${tokens.join(', ')} WITH ${values.join(', ')}`, onNone: () => `DROP MAPPING IF EXISTS FOR ${tokens.join(', ')}` }))}`),
                    ),
                    ...altered.flatMap(Struct.get('severing')),
                ],
                statements: [
                    ...altered.flatMap(Struct.get('renames')),
                    ...altered.flatMap(Struct.get('columns')),
                    ...resolved.created.flatMap((created) => {
                        const deferredNames = new Set(created.deferred.map(Struct.get('name')));
                        return [
                            created.create({ inline: ({ name }) => !deferredNames.has(name) }),
                            ...created.comments,
                            ...created.indexes.map(({ text }) => text([])),
                            ...accessControl(created.table, { grants: {}, rls: false, force: false }, { missing: Option.toArray(created.policy), renames: [], enforced: Option.as(created.policy, true) }),
                        ];
                    }),
                    ...resolved.created.flatMap(({ table, deferred }) => deferred.map((link) => sql`ALTER TABLE ${table} ADD ${formatConstraint(sql, link.name, link.text)}`)),
                    ...altered.flatMap(Struct.get('attached')),
                ],
                concurrent: concurrent.map(Struct.get('statement')),
                runConcurrent: Array.isReadonlyArrayNonEmpty(concurrent)
                    ? Effect.gen(function* () {
                          const session = [...timeouts, { name: 'search_path', value: environment.path }];
                          const names = session.map(Struct.get('name'));
                          const run = runOnConnection(yield* sql.reserve);
                          yield* Effect.acquireRelease(run(sql`SELECT set_config(setting.name, setting.value, false) FROM unnest(${names}::text[], ${session.map(Struct.get('value'))}::text[]) AS setting(name, value)`), () =>
                              sql`SELECT set_config(name, reset_val, false) FROM pg_settings WHERE name = ANY(${names}::text[])`.pipe(run, ignoreConnectionError),
                          );
                          yield* acquireAdvisoryLock(sql, run);
                          return yield* Effect.forEach(concurrent, (step) => step.statement.pipe(run, Effect.when(Effect.map(Effect.forEach(step.observed, run), Array.every(Array.isReadonlyArrayNonEmpty)))), { discard: true });
                      }).pipe(Effect.scoped)
                    : Effect.void,
                undeclared: { indexes: altered.flatMap(({ undeclared }) => undeclared.indexes), policies: altered.flatMap(({ undeclared }) => undeclared.policies), references: altered.flatMap(({ undeclared }) => undeclared.references) },
            });
        }),
        withLock: (sql, effect) => (singleConnection ? acquireAdvisoryLock(sql, (statement) => statement.unprepared) : Effect.flatMap(sql.reserve, (connection) => acquireAdvisoryLock(sql, runOnConnection(connection)))).pipe(Effect.andThen(effect), Effect.scoped),
        currentRole: (sql) => readRole(undefined).pipe(Effect.provideService(SqlClient.SqlClient, sql), Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die), Effect.map(Struct.get('role'))),
        search: makeSearch(extension),
        tenant: (setting, value, effect) =>
            client.withTransaction(
                Effect.andThen(
                    client`SELECT set_config(${setting}, ${Match.value(value).pipe(
                        Match.whenOr(Predicate.isNull, Predicate.isString, (text) => text),
                        Match.when(Predicate.isNumber, String),
                        Match.orElse((bytes) => `\\x${(Predicate.isUint8Array(bytes) ? bytes : new Uint8Array(bytes)).toHex()}`),
                    )}, true)`,
                    effect,
                ),
            ),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { postgresDialect };
