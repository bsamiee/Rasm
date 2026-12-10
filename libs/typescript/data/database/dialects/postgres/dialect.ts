import { traverse } from '@pgsql/traverse';
import type { Node } from '@pgsql/types';
import { Array, Context, Duration, Effect, Equal, Equivalence, Exit, Filter, Formatter, Function, Hash, HashSet, Match, Option, Predicate, Record, Result, Schedule, Schema, Struct } from 'effect';
import { SqlClient, type SqlConnection, type SqlError, SqlSchema, type Statement } from 'effect/sql';
import { deparseSync, loadModule, parseSync } from 'pgsql-parser';
import type { Catalog } from '#/catalog';
import { Engine } from '#/engine';
import { ReconciliationError } from '#/errors';
import type { Column } from '#/schema/column';
import { Reconciliation } from '#/schema/reconciliation';
import { Table } from '#/schema/table';

// --- [TYPES] ---------------------------------------------------------------------------

interface ColumnStorage {
    readonly type: string;
    readonly extract: '#>' | '#>>';
    readonly element: (sql: SqlClient.SqlClient, text: Statement.Fragment) => Statement.Fragment;
    readonly domain: (sql: SqlClient.SqlClient, subject: Statement.Fragment) => readonly Statement.Fragment[];
}
type MatchedPgTable = Reconciliation<PgTable>['matched'][number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const trigram = { extension: 'pg_trgm', classes: { gin: 'gin_trgm_ops', gist: 'gist_trgm_ops' } } as const;
const confdeltype = { 'NO ACTION': 'a', RESTRICT: 'r', CASCADE: 'c', 'SET NULL': 'n', 'SET DEFAULT': 'd' } as const satisfies Record.ReadonlyRecord<Table['references'][number]['onDelete'], string>;
const privileges = { runtime: ['SELECT', 'INSERT', 'UPDATE', 'DELETE'], reader: ['SELECT'] } as const;
const lockSchedule = Schedule.min([Schedule.exponential('10 millis'), Schedule.spaced('1 second')]).pipe(Schedule.jittered);
const stored = (type: string): ColumnStorage => ({ type, extract: '#>>', element: (sql, text) => sql`(${text})::${sql.literal(type)}`, domain: Array.empty });
const finiteCheck: ColumnStorage['domain'] = (sql, subject) => [sql`${subject} NOT IN ('NaN', 'Infinity', '-Infinity')`];
const columnStorage = {
    text: stored('text'),
    uuid: stored('uuid'),
    json: { ...stored('jsonb'), extract: '#>' },
    instant: { ...stored('timestamptz(3)'), domain: (sql, subject) => [sql`isfinite(${subject})`] },
    integer: stored('bigint'),
    decimal: { ...stored('numeric'), domain: finiteCheck },
    real: { ...stored('double precision'), domain: finiteCheck },
    boolean: stored('boolean'),
    blob: { ...stored('bytea'), element: (sql, text) => sql`decode(${text}, 'hex')` },
} as const satisfies Record.ReadonlyRecord<Column['kind'], ColumnStorage>;
const defaultOpclasses = Record.map(columnStorage, () => Option.none());
const opclasses: Record.ReadonlyRecord<Table['indexes'][number]['method'], Partial<Record.ReadonlyRecord<Column['kind'], ReturnType<NonNullable<Engine['Service']['opclass']>>>>> = {
    btree: defaultOpclasses,
    gin: { text: Option.some({ name: trigram.classes.gin, extensions: [trigram.extension] }), json: Option.some({ name: 'jsonb_path_ops', extensions: [] }) },
    gist: { text: Option.some({ name: trigram.classes.gist, extensions: [trigram.extension] }) },
    brin: Struct.omit(defaultOpclasses, ['json', 'boolean']),
};

// --- [MODELS] --------------------------------------------------------------------------

const decodeColumnRef = Schema.decodeUnknownOption(Schema.Struct({ fields: Schema.NonEmptyArray(Schema.Unknown) }));
const Environment = Schema.Struct({
    migrator: Schema.String,
    path: Schema.String,
    absent: Schema.Array(Schema.String),
    configurations: Schema.Struct({
        name: Schema.String,
        configuration: Schema.String,
        configured: Schema.Boolean,
        drift: Schema.Array(Schema.Struct({ tokens: Schema.NonEmptyArray(Schema.String), dictionaries: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromNullOr) })),
    }).pipe(Schema.Array, Schema.fromJsonString),
});
class PgObject extends Schema.Class<PgObject, { readonly brand: unique symbol }>('PgObject')({ name: Schema.String, comment: Schema.OptionFromNullOr(Schema.String) }) {
    get identity() {
        return Option.flatMap(this.comment, Reconciliation.Identity.decode);
    }
}
class PgAttribute extends PgObject.extend<PgAttribute>('PgAttribute')({
    type: Schema.String,
    textual: Schema.Boolean,
    expression: Schema.OptionFromNullOr(Schema.String),
    generated: Schema.OptionFromNullOr(Schema.Literals(['STORED', 'VIRTUAL'])),
    required: Schema.Boolean,
    sources: Schema.Array(Schema.String),
}) {
    bothGenerated(wants: PgAttribute) {
        return Option.isSome(this.generated) && Option.isSome(wants.generated);
    }
    hasSameShape(wants: PgAttribute) {
        return this.type === wants.type && this.required === wants.required && Equal.equals(this.generated, wants.generated);
    }
    get definition() {
        const generated = Option.zipWith(this.expression, this.generated, (expr, kind) => `GENERATED ALWAYS AS (${expr}) ${kind}`).pipe(Option.toArray);
        const preset = Option.isNone(this.generated) ? Option.map(this.expression, (expr) => `DEFAULT ${expr}`).pipe(Option.toArray) : [];
        return [this.type, ...generated, ...(this.required ? ['NOT NULL'] : []), ...preset].join(' ');
    }
}
class PgTable extends PgObject.extend<PgTable>('PgTable')({
    rls: Schema.Boolean,
    force: Schema.Boolean,
    grants: Schema.Record(Schema.String, Schema.Array(Schema.String)),
    columns: Schema.Array(PgAttribute),
    checks: Schema.Array(Schema.Struct({ name: Schema.String, definition: Schema.String, columns: Schema.Array(Schema.String) })),
    references: Schema.Array(Schema.Struct({ name: Schema.String, columns: Schema.NonEmptyArray(Schema.String), target: Schema.String, onDelete: Schema.Literals(Record.values(confdeltype)).transform(Record.keys(confdeltype)) })),
    invalid: Schema.Array(Schema.String),
    unenforced: Schema.Array(Schema.String),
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
    policies: Schema.Array(Schema.Struct({ name: Schema.String, using: Schema.NullOr(Schema.String), check: Schema.NullOr(Schema.String), roles: Schema.Array(Schema.String) })),
}) {
    static readonly #named = Function.memoize((table: PgTable): Record.ReadonlyRecord<string, PgAttribute> => Record.fromIterableBy(table.columns, Struct.get('name')));
    get named(): Record.ReadonlyRecord<string, PgAttribute> {
        return PgTable.#named(this);
    }
    columnChecks(column: string) {
        return HashSet.fromIterable(
            this.checks
                .filter(({ columns }) => Predicate.isTupleOf(columns, 1) && columns[0] === column)
                .map(({ definition }) => {
                    const parsed = parseSync(`ALTER TABLE _ ADD ${definition}`);
                    traverse(parsed, {
                        ColumnRef: (ref) => {
                            decodeColumnRef(ref.node).pipe(
                                Option.filter(({ fields }) => Equal.equals(Array.lastNonEmpty(fields), { String: { sval: column } })),
                                Option.match({ onNone: Function.constVoid, onSome: () => ref.replaceWith({ ColumnRef: { fields: [{ String: { sval: '$column' } }] } } satisfies Node) }),
                            );
                        },
                    });
                    return deparseSync(parsed);
                }),
        );
    }
    hasColumnDrift(now: PgAttribute, { definition }: MatchedPgTable['fields'][number]) {
        return Option.exists(Record.get(this.named, definition.column.name), (wants) => !now.bothGenerated(wants) && (!now.hasSameShape(wants) || !Equal.equals(now.expression, wants.expression)));
    }
    hasCheckDrift(live: PgTable, now: PgAttribute, { definition, recordedDigest }: MatchedPgTable['fields'][number]) {
        return Option.match(recordedDigest, {
            onSome: (digest) => digest !== definition.digest,
            onNone: () => !Equal.equals(live.columnChecks(now.name), this.columnChecks(definition.column.name)),
        });
    }
}
const ObservedPg = Schema.Struct({ observed: Schema.fromJsonString(Schema.Struct({ tables: Schema.Array(PgTable), staged: Schema.Array(PgTable) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IDENTIFIERS]

const identifier = (parts: readonly string[]) => {
    const name = parts.join('_');
    const suffix = `_${(Hash.string(name) >>> 0).toString(36)}`;
    const encoder = new TextEncoder();
    const buffer = new Uint8Array(63);
    return encoder.encodeInto(name, buffer).read === name.length ? name : `${name.slice(0, encoder.encodeInto(name, buffer.subarray(suffix.length)).read)}${suffix}`;
};

// --- [SEARCH]

const textSearchConfig = ({ configuration, filters }: { readonly configuration: string; readonly filters: readonly string[] }) => identifier([configuration, ...filters]);
const textSearchDocument = (sql: SqlClient.SqlClient, { columns, tokenizer }: Option.Option.Value<Table['search']>): Statement.Fragment => {
    const joined = sql.join(` || ' ' || `, false)(columns.map(({ name }) => sql`coalesce(${sql(name)}, '')`));
    return Table.Tokenizer.$is('Words')(tokenizer) ? sql`to_tsvector(${sql.literal(Reconciliation.literal(textSearchConfig(tokenizer)))}, ${joined})` : joined;
};

// --- [RECONCILE]

const ignoreConnectionError = <A>(effect: Effect.Effect<A, SqlError.SqlError>) =>
    effect.pipe(
        Effect.catchReason('SqlError', 'ConnectionError', () => Effect.void),
        Effect.orDie,
    );
const runOnConnection = (connection: SqlConnection.Connection) => (statement: Statement.Statement<object>) => connection.executeUnprepared(...statement.compile(true), undefined);
const formatComment = (sql: SqlClient.SqlClient, { table, column }: { readonly table: Statement.Fragment; readonly column: Option.Option<string> }, text: Option.Option<string>) =>
    sql`COMMENT ON ${Option.match(column, { onNone: () => sql`TABLE ${table}`, onSome: (name) => sql`COLUMN ${table}.${sql(name)}` })} IS ${sql.literal(Option.match(text, { onNone: () => 'NULL', onSome: Reconciliation.literal }))}`;
const formatStamps = (sql: SqlClient.SqlClient, target: { readonly table: Statement.Fragment; readonly column: Option.Option<string>; readonly name: string }, { recorded, identity }: Pick<MatchedPgTable, 'recorded' | 'identity'>) => {
    const text = Option.liftPredicate(identity, (stamp) => !Equal.equals(stamp, { origin: target.name, generation: 0 })).pipe(Option.map(Formatter.formatJson));
    return Option.contains(recorded, identity) || (Option.isNone(text) && Option.isNone(recorded)) ? [] : [formatComment(sql, target, text)];
};
const acquireAdvisoryLock = (sql: SqlClient.SqlClient, run: (statement: Statement.Statement<object>) => Effect.Effect<readonly unknown[], SqlError.SqlError>) =>
    Effect.acquireRelease(Effect.repeat(run(sql`SELECT 1 WHERE pg_try_advisory_lock(hashtextextended(current_schema(), 0))`), { until: Array.isReadonlyArrayNonEmpty, schedule: lockSchedule }), () => ignoreConnectionError(run(sql`SELECT pg_advisory_unlock(hashtextextended(current_schema(), 0))`)));
const anonymousBlock = (sql: SqlClient.SqlClient, statements: readonly Statement.Statement<object>[]) => sql`DO ${sql.literal(Reconciliation.literal(['BEGIN', ...statements.map((statement) => `${statement.compile(true)[0]};`), 'END'].join(' ')))}`;
const alignNamed =
    (previousIdentifier: MatchedPgTable['previousIdentifier']) =>
    <W extends { readonly name: string; readonly parts: readonly string[] }, L extends { readonly name: string }>(wanted: readonly W[], live: readonly L[], fits: (row: L, item: W) => boolean) => {
        const named = new Map(live.map((row) => [row.name, row]));
        const pairs = wanted.map((item) => ({ item, prior: previousIdentifier(item.parts) }));
        const placed = pairs.map(({ item, prior }) => {
            const present = Option.fromUndefinedOr(named.get(item.name));
            const before = prior === item.name ? Option.none() : Option.fromUndefinedOr(named.get(prior));
            const kept = Option.exists(present, (row) => fits(row, item));
            const renamed = Option.filter(before, (row) => Option.isNone(present) && fits(row, item));
            const dropped = [...(kept ? [] : Option.toArray(present)), ...(Option.isSome(renamed) ? [] : Option.toArray(before))];
            return { item, renamed: Option.map(renamed, Struct.get('name')), missing: !kept && Option.isNone(renamed), dropped };
        });
        const claimed = new Set(pairs.flatMap(({ item, prior }) => [item.name, prior]));
        return { placed, foreign: live.filter(({ name }) => !claimed.has(name)) };
    };

// --- [QUERIES]

const readRole = SqlSchema.findOne({
    Request: Schema.Void,
    Result: Schema.Struct({ role: Schema.String }),
    execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT current_user AS role`),
});
const trigramNamespace = SqlSchema.findOne({
    Request: Schema.Void,
    Result: Schema.Struct({ namespace: Schema.String }),
    execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT quote_ident(n.nspname) AS namespace FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = ${trigram.extension}`),
});

// --- [DIALECT]

const formatConstraint: NonNullable<Engine['Service']['constraint']> = (sql, name, text) => sql`CONSTRAINT ${sql(name)} ${text}`;
const pgDdl: Omit<Engine['Service'], 'transformQueryNames' | 'plan' | 'rows'> = {
    identifier,
    type: ({ kind }) => columnStorage[kind].type,
    constant: ({ kind }, value) =>
        Match.value(kind).pipe(
            Match.when('boolean', () => `${value === 1}`),
            Match.whenOr('integer', 'real', () => `${value}`),
            Match.orElse(() => Reconciliation.literal(`${value}`)),
        ),
    codePoints: (sql, subject) => sql`char_length(${subject})`,
    cased: (sql, subject, casing) => sql`${sql.literal(casing)}(${subject}::text) = ${subject}::text`,
    domain: (sql, subject, kind) => columnStorage[kind].domain(sql, subject),
    generatedExpression: (sql, { kind }, { from, path }) => sql`(${sql(from)} ${sql.literal(columnStorage[kind].extract)} ARRAY[${sql.literal(path.map(Reconciliation.literal).join(', '))}])::${sql.literal(columnStorage[kind].type)}`,
    generatedClause: (sql, expression) => sql`GENERATED ALWAYS AS (${expression}) VIRTUAL`,
    constraint: formatConstraint,
    casefold: (sql, name) => sql`casefold(${sql(name)} COLLATE pg_unicode_fast)`,
    opclass: (method, kind) => opclasses[method][kind] ?? Option.none(),
    indexExpression: (sql, expression) => sql`(${expression})`,
    methods: Struct.keys(opclasses),
    covering: (sql, { include }) => ({ keys: [], clause: Array.isReadonlyArrayNonEmpty(include) ? [sql`INCLUDE (${sql.csv(include.map((name) => sql`${sql(name)}`))})`] : [] }),
    rename: (sql, from, to) => sql`ALTER TABLE ${sql(from)} RENAME TO ${to}`,
    fulltext: (sql, tableName, search) => {
        const name = identifier([tableName, 'search']);
        const body = textSearchDocument(sql, search);
        const { key, extensions, configuration } = Table.Tokenizer.$match(search.tokenizer, {
            Trigram: () => ({ key: sql`(${body}) ${sql.literal(trigram.classes.gin)}`, extensions: [trigram.extension], configuration: Option.none() }),
            Words: ({ configuration: base, filters }) => ({
                key: body,
                extensions: Array.empty<string>(),
                configuration: Array.isReadonlyArrayNonEmpty(filters) ? Option.some({ name: textSearchConfig({ configuration: base, filters }), configuration: base, filters }) : Option.none(),
            }),
        });
        return {
            indexes: [{ name, parts: ['search'], extensions, configuration, text: (modifiers, target) => sql`CREATE INDEX ${sql.join(' ', false)([...modifiers, sql`${sql(name)}`])} ON ${target === undefined ? sql`${sql(tableName)}` : target(tableName)} USING gin (${key})` }],
            virtual: Option.none(),
        };
    },
    policy: (sql, tableName, { column, setting }) => {
        const policy = identifier([tableName, 'tenant']);
        const rule = sql`${sql(column.name)} = nullif(current_setting(${sql.literal(Reconciliation.literal(setting))}, true), '')::${sql.literal(columnStorage[column.kind].type)}`;
        return { name: policy, parts: ['tenant'], rule, text: (role, target) => sql`CREATE POLICY ${sql(policy)} ON ${target === undefined ? sql`${sql(tableName)}` : target(tableName)} TO ${role} USING (${rule}) WITH CHECK (${rule})` };
    },
    comment: (sql, name, identity) => ({ statements: (table, column) => formatStamps(sql, { table, column, name }, { recorded: Option.none(), identity }) }),
    refusals: ({ name, columns, indexes }) => {
        const named = Record.fromIterableBy(Record.values(columns), Struct.get('name'));
        const refused = indexes.flatMap(({ keys, method }) =>
            Array.filterMap(keys, ({ column, casefold }) =>
                Record.get(named, column).pipe(
                    Option.filter((entry) => opclasses[method][casefold ? 'text' : entry.kind] === undefined),
                    Option.map(Struct.get('name')),
                    Result.fromOption(Function.constVoid),
                ),
            ),
        );
        const shortened = [name, ...Record.keys(named)].filter((label) => identifier([label]) !== label);
        return [...ReconciliationError.unsupported(name, 'opclass', refused), ...ReconciliationError.unsupported(name, 'identifier', shortened)];
    },
    role: (sql) => readRole(undefined).pipe(Effect.provideService(SqlClient.SqlClient, sql), Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die), Effect.map(Struct.get('role'))),
    transactional: true,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const postgresDialect = Effect.fnUntraced(function* (client: SqlClient.Base & { readonly config: { readonly transformQueryNames?: ((name: string) => string) | undefined } }, { batched, singleConnection }: { readonly batched: boolean; readonly singleConnection: boolean }) {
    const writes = Engine.Writes.of({
        batched,
        jsonField: (sql, field) => sql`e.value ->> ${sql.literal(Reconciliation.literal(field))}`,
        rowSource: (sql, body, order) => sql`jsonb_array_elements(${body}) e(value) ORDER BY ${order}`,
        upsert: ({ sql, table, onConflictDoNothing, keys, identity, insertInto, aliases }, body, set) => {
            const previous = sql('#previous');
            const parts = set.map(({ name }) => sql`${sql(name)}`);
            const conflict = Array.isReadonlyArrayNonEmpty(parts)
                ? sql`ON CONFLICT (${keys()}) DO UPDATE SET ${sql.csv(parts.map((part) => sql`${part} = excluded.${part}`))} WHERE (${sql.csv(parts.map((part) => sql`${table}.${part}`))}) IS DISTINCT FROM (${sql.csv(parts.map((part) => sql`excluded.${part}`))})`
                : onConflictDoNothing;
            return [insertInto(body, sql`WITH (OLD AS ${previous}) ${identity}, ${previous} IS NULL AS ${aliases.inserted}`, conflict)];
        },
        ensure: ({ sql, keys, projection, insertInto }, body) => {
            const outer = sql.literal('t.');
            const held = insertInto(body, sql.literal('*'), sql`ON CONFLICT (${keys()}) DO SELECT`);
            return [sql`WITH held AS (${held}) SELECT DISTINCT ON (${keys(outer)}) ${projection(outer)} FROM held t ORDER BY ${keys(outer)}`];
        },
    });
    const extension = yield* Effect.cachedWithTTL(trigramNamespace(undefined).pipe(Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die), Effect.map(Struct.get('namespace'))), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero));
    return Context.make(Engine, {
        ...pgDdl,
        transformQueryNames: client.config.transformQueryNames ?? Function.identity,
        plan: Effect.fnUntraced(function* (sql: SqlClient.SqlClient, catalog: Catalog, runtime: Option.Option<string>) {
            const compiled = yield* Reconciliation.ddl(sql, pgDdl, catalog);
            const indexes = compiled.tables.flatMap(Struct.get('indexes'));
            const configurations = Function.pipe(
                Array.filterMap(indexes, Filter.fromPredicateOption(Struct.get('configuration'))),
                Array.dedupeWith((left, right) => left.name === right.name),
            );
            const required = Array.dedupe(indexes.flatMap(Struct.get('extensions')));
            const filters = Array.dedupe(configurations.flatMap(Struct.get('filters')));
            const timeouts = Option.match(catalog.timeouts, { onNone: () => [], onSome: ({ lock, transaction }) => Record.collect({ lock_timeout: lock, transaction_timeout: transaction }, (name, limit) => ({ name, value: Duration.toMillis(limit).toString() })) });
            const preamble = timeouts.map(({ name, value }) => sql`SET LOCAL ${sql.literal(name)} = ${sql.literal(value)}`);
            const prelude = yield* sql.batch([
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
            const environment = yield* Option.flatMap(Array.last(prelude), Array.head).pipe(Effect.fromOption, Effect.flatMap(Schema.decodeUnknownEffect(Environment)), Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die));
            const absent = new Set(environment.absent);
            const existing = new Set(environment.configurations.filter(Struct.get('configured')).map(Struct.get('name')));
            const role = Option.match(runtime, { onNone: () => sql.literal('PUBLIC'), onSome: (name) => sql`${sql(name)}` });
            const temporary = (name: string) => sql`pg_temp.${sql(name)}`;
            const [, catalogRows] = yield* sql.batch([
                anonymousBlock(sql, [
                    ...compiled.tables.map(({ create }) => sql`${create({ target: temporary, inline: Function.constFalse })} ON COMMIT DROP`),
                    ...indexes.filter(({ extensions, configuration }) => absent.isDisjointFrom(new Set(extensions)) && Option.match(configuration, { onNone: Function.constTrue, onSome: ({ name }) => existing.has(name) })).map(({ text }) => text([], temporary)),
                    ...Array.filterMap(compiled.tables, Filter.fromPredicateOption(Struct.get('policy'))).map(({ text }) => text(role, temporary)),
                ]),
                sql`WITH relations AS (SELECT c.oid, c.relname, c.relowner, c.relacl, c.relrowsecurity, c.relforcerowsecurity, c.relnamespace = pg_my_temp_schema() AS staged FROM pg_class c WHERE c.relnamespace IN (current_schema()::regnamespace, pg_my_temp_schema()) AND c.relkind = 'r'),
        constraints AS (SELECT n.oid, n.conrelid, n.conname, n.contype, n.convalidated, n.conenforced, n.confrelid, n.confdeltype,
            array(SELECT a.attname::text FROM unnest(n.conkey) WITH ORDINALITY k(number, position) JOIN pg_attribute a ON (a.attrelid, a.attnum) = (n.conrelid, k.number) ORDER BY k.position) AS columns
            FROM pg_constraint n JOIN relations r ON r.oid = n.conrelid),
        described AS (SELECT r.staged, json_build_object('name', r.relname, 'comment', obj_description(r.oid, 'pg_class'), 'rls', r.relrowsecurity, 'force', r.relforcerowsecurity,
            'grants', coalesce((SELECT json_object_agg(g.grantee, g.held) FROM (SELECT o.rolname AS grantee, array_agg(a.privilege_type::text) AS held FROM aclexplode(r.relacl) a JOIN pg_roles o ON o.oid = a.grantee WHERE a.grantee <> r.relowner GROUP BY o.rolname) g), '{}'::json),
            'columns', array(SELECT json_build_object('name', a.attname, 'comment', col_description(a.attrelid, a.attnum), 'type', format_type(a.atttypid, a.atttypmod), 'textual', t.typcategory = 'S', 'expression', pg_get_expr(d.adbin, d.adrelid), 'generated', CASE a.attgenerated WHEN 's' THEN 'STORED' WHEN 'v' THEN 'VIRTUAL' END,
                'required', EXISTS (SELECT 1 FROM pg_constraint n WHERE n.conrelid = a.attrelid AND n.contype = 'n' AND n.conkey = ARRAY[a.attnum] AND n.convalidated),
                'sources', array(SELECT s.attname::text FROM pg_depend p JOIN pg_attribute s ON (s.attrelid, s.attnum) = (p.refobjid, p.refobjsubid) WHERE p.classid = 'pg_attrdef'::regclass AND p.objid = d.oid AND p.refobjsubid > 0 AND s.attnum <> a.attnum))
                FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid LEFT JOIN pg_attrdef d ON (d.adrelid, d.adnum) = (a.attrelid, a.attnum) WHERE a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum),
            'checks', array(SELECT json_build_object('name', n.conname, 'definition', pg_get_constraintdef(n.oid, true), 'columns', n.columns) FROM constraints n WHERE n.conrelid = r.oid AND n.contype = 'c'),
            'references', array(SELECT json_build_object('name', n.conname, 'columns', n.columns, 'target', t.relname, 'onDelete', n.confdeltype::text) FROM constraints n JOIN pg_class t ON t.oid = n.confrelid WHERE n.conrelid = r.oid AND n.contype = 'f'),
            'invalid', array(SELECT n.conname::text FROM constraints n WHERE n.conrelid = r.oid AND n.conenforced AND NOT n.convalidated),
            'unenforced', array(SELECT n.conname::text FROM constraints n WHERE n.conrelid = r.oid AND NOT n.conenforced),
            'indexes', array(SELECT json_build_object('name', i.relname, 'oid', x.indexrelid::bigint, 'valid', x.indisvalid, 'definition', pg_get_indexdef(x.indexrelid),
                'columns', array(SELECT a.attname::text FROM pg_depend p JOIN pg_attribute a ON (a.attrelid, a.attnum) = (p.refobjid, p.refobjsubid) WHERE p.objid = x.indexrelid AND p.classid = 'pg_class'::regclass AND p.refobjsubid > 0),
                'shape', json_build_object('unique', x.indisunique, 'method', am.amname, 'width', x.indnkeyatts, 'predicate', pg_get_expr(x.indpred, x.indrelid, true),
                    'keys', array(SELECT coalesce(a.attname::text, pg_get_indexdef(x.indexrelid, k, true)) FROM generate_series(1, x.indnatts) k LEFT JOIN pg_attribute a ON a.attrelid = x.indrelid AND a.attnum = x.indkey[k - 1] ORDER BY k),
                    'classes', array(SELECT o.opcname::text FROM unnest(x.indclass) WITH ORDINALITY u(oid, position) JOIN pg_opclass o ON o.oid = u.oid ORDER BY u.position)))
                FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid JOIN pg_am am ON am.oid = i.relam WHERE x.indrelid = r.oid AND pg_get_indexdef(x.indexrelid) IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = x.indexrelid AND k.conrelid = x.indrelid)),
            'policies', array(SELECT json_build_object('name', p.polname, 'using', pg_get_expr(p.polqual, p.polrelid, true), 'check', pg_get_expr(p.polwithcheck, p.polrelid, true), 'roles', p.polroles::regrole[]::text[]) FROM pg_policy p WHERE p.polrelid = r.oid)) AS relation
            FROM relations r)
        SELECT json_build_object('tables', array(SELECT d.relation FROM described d WHERE NOT d.staged), 'staged', array(SELECT d.relation FROM described d WHERE d.staged))::text AS observed`,
            ]);
            const observed = yield* Array.head(catalogRows).pipe(Effect.fromOption, Effect.flatMap(Schema.decodeUnknownEffect(ObservedPg)), Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die), Effect.map(Struct.get('observed')));
            const resolved = compiled.diff(observed.tables);
            const populated = yield* resolved.populated;
            yield* Effect.when(
                Effect.promise(() => loadModule()),
                Effect.succeed(resolved.matched.some((table) => table.owned && table.fields.some(({ owned, definition, found, recordedDigest }) => owned && !definition.column.retype && Option.isSome(found) && Option.isNone(recordedDigest)))),
            );
            const grantees = [...Option.toArray(runtime).map((grantee) => ({ grantee, privileges: privileges.runtime })), ...Option.toArray(catalog.reader).map((grantee) => ({ grantee, privileges: privileges.reader }))].filter(({ grantee }) => grantee !== environment.migrator);
            const drifted = new Set(environment.configurations.filter(({ drift }) => Array.isReadonlyArrayNonEmpty(drift)).map(Struct.get('name')));
            const accessControl = ({ table, policy, previousIdentifier }: Pick<MatchedPgTable, 'table' | 'policy' | 'previousIdentifier'>, held: Pick<PgTable, 'grants' | 'rls' | 'force' | 'policies'>, wanted: PgTable['policies']) => [
                ...Array.filterMap(grantees, (grant) => {
                    const missing = Array.difference(grant.privileges, Option.getOrElse(Record.get(held.grants, grant.grantee), Array.empty<string>));
                    return Array.isReadonlyArrayNonEmpty(missing) ? Result.succeed(sql`GRANT ${sql.literal(missing.join(', '))} ON ${table} TO ${sql(grant.grantee)}`) : Result.failVoid;
                }),
                ...Option.match(policy, {
                    onNone: Array.empty<Statement.Statement<object>>,
                    onSome: (rule) => {
                        const rules = Record.fromIterableBy(wanted, Struct.get('name'));
                        const { placed } = alignNamed(previousIdentifier)([rule], held.policies, (row, item) => Option.contains(Record.get(rules, item.name), { ...row, name: item.name }));
                        return [
                            ...(held.rls ? [] : [sql`ALTER TABLE ${table} ENABLE ROW LEVEL SECURITY`]),
                            ...(held.force ? [] : [sql`ALTER TABLE ${table} FORCE ROW LEVEL SECURITY`]),
                            ...placed.flatMap(({ item, renamed, missing, dropped }) => [...Option.toArray(renamed).map((from) => sql`ALTER POLICY ${sql(from)} ON ${table} RENAME TO ${sql(item.name)}`), ...dropped.map(({ name }) => sql`DROP POLICY ${sql(name)} ON ${table}`), ...(missing ? [item.text(role)] : [])]),
                        ];
                    },
                }),
            ];
            const staged = Record.fromIterableBy(observed.staged, Struct.get('name'));
            const altered = Array.filterMap(resolved.matched, (entry) =>
                Option.match(Record.get(staged, entry.declared.name), {
                    onNone: () => Result.failVoid,
                    onSome: (desired) => {
                        const { declared, table, live, fields } = entry;
                        const align = alignNamed(entry.previousIdentifier);
                        const checks = Array.filterMap(entry.definitions, Filter.fromPredicateOption(Struct.get('check')));
                        const labels = align(checks, live.checks, Function.constTrue);
                        const links = align(entry.foreignKeys, live.references, (row, link) => Equal.equals({ columns: Array.map(row.columns, entry.renamed), target: resolved.resolveTarget(row.target).name, onDelete: row.onDelete }, Struct.pick(link, ['columns', 'target', 'onDelete'])));
                        const constraintRenames = new Map(
                            Iterator.concat(labels.placed, links.placed).flatMap(({ item, renamed }) =>
                                renamed.pipe(
                                    Option.map((from) => [from, item.name] as const),
                                    Option.toArray,
                                ),
                            ),
                        );
                        const relabeled = (constraint: string) => constraintRenames.get(constraint) ?? constraint;
                        const declaredConstraints = new Set(Iterator.concat(checks, entry.foreignKeys).map(Struct.get('name')));
                        const droppedLinks = links.placed.flatMap(({ dropped }) => dropped.map(Struct.get('name')));
                        const addedLinks = links.placed.filter(Struct.get('missing')).map(Struct.get('item'));
                        const wantedIndexes = Record.fromIterableBy(desired.indexes, Struct.get('name'));
                        const indexed = align(entry.indexes, live.indexes, (row, index) => row.valid && Option.exists(Record.get(wantedIndexes, index.name), (target) => Equal.equals(Struct.evolve(row.shape, { keys: Array.map(entry.renamed) }), target.shape)));
                        const retiredIndexes = new Set(entry.retiredIndexes);
                        const [retired, undeclared] = Array.partition(
                            indexed.foreign,
                            Filter.fromPredicate(({ name }) => retiredIndexes.has(name)),
                        );
                        const located = entry.owned ? Array.filterMap(fields, (field) => Option.zipWith(Record.get(desired.named, field.definition.column.name), field.found, (wants, now) => ({ ...field, wants, now })).pipe(Result.fromOption(Function.constVoid))) : [];
                        const [derived, held] = Array.partition(
                            located,
                            Filter.fromPredicate(({ wants, now }) => now.bothGenerated(wants)),
                        );
                        const retypedColumns = held.filter((field) => field.definition.column.retype || (field.owned && desired.hasCheckDrift(live, field.now, field)));
                        const retyping = new Set(retypedColumns.map(({ definition }) => definition.column.name));
                        const moved = new Set(retypedColumns.filter(({ wants, now }) => now.type !== wants.type).map(({ now }) => now.name));
                        const [expressed, regenerated] = Array.partition(
                            derived,
                            Filter.fromPredicate(({ wants, now }) => now.hasSameShape(wants) && moved.isDisjointFrom(new Set(now.sources))),
                        );
                        const excluded = new Set([...regenerated.map(({ now }) => now.name), ...entry.dropping.map(Struct.get('name'))]);
                        const dependents = live.columns.filter((row) => Option.isSome(row.generated) && !excluded.has(row.name) && !moved.isDisjointFrom(new Set(row.sources)));
                        const depending = new Set(dependents.map(Struct.get('name')));
                        const constrained = (rows: PgTable['checks']) => rows.filter(({ columns }) => Predicate.isTupleOf(columns, 1) && retyping.has(columns[0]));
                        const had = constrained(live.checks.map(Struct.evolve({ name: relabeled, columns: Array.map(entry.renamed) })));
                        const needs = constrained(desired.checks);
                        const unmatched = Array.differenceWith(Equivalence.mapInput(Equivalence.String, ({ definition }: PgTable['checks'][number]) => definition));
                        const obsoleteChecks = unmatched(had, needs);
                        const missingChecks = unmatched(needs, had);
                        const tightened = retypedColumns.filter(({ wants, now }) => wants.required && !now.required).map(({ definition }) => ({ column: definition.column.name, name: identifier([declared.name, definition.column.name, 'not', 'null']) }));
                        const changes = retypedColumns.flatMap(({ definition, wants, now }) => {
                            const column = sql(definition.column.name);
                            return [
                                ...(now.type === wants.type ? [] : [sql`ALTER COLUMN ${column} TYPE ${sql.literal(wants.type)} USING ${column}::${sql.literal(wants.type)}`]),
                                ...(Equal.equals(now.expression, wants.expression) || Option.isSome(wants.generated) ? [] : [Option.match(wants.expression, { onNone: () => sql`ALTER COLUMN ${column} DROP DEFAULT`, onSome: (expression) => sql`ALTER COLUMN ${column} SET DEFAULT ${sql.literal(expression)}` })]),
                                ...(now.required && !wants.required ? [sql`ALTER COLUMN ${column} DROP NOT NULL`] : []),
                            ];
                        });
                        const added = [
                            ...Array.filterMap(
                                entry.added,
                                Filter.fromPredicateOption((definition) => Option.map(Record.get(desired.named, definition.column.name), (row) => ({ row, definition }))),
                            ),
                            ...regenerated.map(({ definition, wants }) => ({ row: wants, definition })),
                        ];
                        const adding = new Set(added.map(({ definition }) => definition.column.name));
                        const additions = desired.checks.filter(({ columns }) => Array.isReadonlyArrayNonEmpty(columns) && new Set(columns).isSubsetOf(adding));
                        const validated = Array.dedupe([...Array.difference(live.invalid.map(relabeled), [...obsoleteChecks.map(Struct.get('name')), ...droppedLinks]), ...[...tightened, ...missingChecks, ...additions, ...addedLinks].map(Struct.get('name'))]);
                        return Result.succeed({
                            renames: [
                                ...constraintRenames.entries().map(([from, to]) => sql`ALTER TABLE ${table} RENAME CONSTRAINT ${sql(from)} TO ${sql(to)}`),
                                ...Array.filterMap(
                                    indexed.placed,
                                    Filter.fromPredicateOption(({ item, renamed }) => Option.map(renamed, (from) => sql`ALTER INDEX ${sql(from)} RENAME TO ${sql(item.name)}`)),
                                ),
                            ],
                            statements: [
                                ...[...entry.dropping, ...regenerated.map(({ definition }) => definition.column)].map(({ name }) => sql`ALTER TABLE ${table} DROP COLUMN ${sql(name)}`),
                                ...obsoleteChecks.map(({ name }) => sql`ALTER TABLE ${table} DROP CONSTRAINT ${sql(name)}`),
                                ...dependents.map(({ name }) => sql`ALTER TABLE ${table} DROP COLUMN ${sql(name)}`),
                                ...retypedColumns
                                    .filter(({ wants, now }) => now.type !== wants.type && !now.textual)
                                    .map(({ definition, wants, now }) =>
                                        anonymousBlock(sql, [
                                            sql`IF EXISTS (SELECT 1 FROM ${table} WHERE (${sql(definition.column.name)}::${sql.literal(wants.type)})::${sql.literal(now.type)} IS DISTINCT FROM ${sql(definition.column.name)}) THEN RAISE EXCEPTION 'ALTER COLUMN %.% TYPE % changes stored values', ${sql.literal([declared.name, definition.column.name, wants.type].map(Reconciliation.literal).join(', '))} USING ERRCODE = 'check_violation'; END IF`,
                                        ]),
                                    ),
                                ...[changes].filter(Array.isReadonlyArrayNonEmpty).map((all) => sql`ALTER TABLE ${table} ${sql.csv(all)}`),
                                ...tightened.map(({ column, name }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} NOT NULL ${sql(column)} NOT VALID`),
                                ...missingChecks.map(({ name, definition }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} ${sql.literal(definition)} NOT VALID`),
                                ...dependents.flatMap((row) => [sql`ALTER TABLE ${table} ADD COLUMN ${sql(row.name)} ${sql.literal(row.definition)}`, ...Option.toArray(row.comment).map((text) => formatComment(sql, { table, column: Option.some(row.name) }, Option.some(text)))]),
                                ...live.indexes.filter(({ columns }) => !depending.isDisjointFrom(new Set(columns))).map(({ definition }) => sql`${sql.literal(definition)}`),
                                ...added.map(({ definition, row }) => sql`ALTER TABLE ${table} ADD COLUMN ${sql(definition.column.name)} ${sql.literal(row.definition)}`),
                                ...additions.map(({ name, definition }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} ${sql.literal(definition)} NOT VALID`),
                                ...Array.filterMap(expressed, ({ definition, wants, now }) =>
                                    Option.filter(wants.expression, () => !Equal.equals(now.expression, wants.expression)).pipe(
                                        Option.map((expression) => sql`ALTER TABLE ${table} ALTER COLUMN ${sql(definition.column.name)} SET EXPRESSION AS (${sql.literal(expression)})`),
                                        Result.fromOption(Function.constVoid),
                                    ),
                                ),
                                ...droppedLinks.map((name) => sql`ALTER TABLE ${table} DROP CONSTRAINT ${sql(name)}`),
                                ...addedLinks.map(({ name, text }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} ${text} NOT VALID`),
                                ...accessControl(entry, live, desired.policies),
                                ...formatStamps(sql, { table, column: Option.none(), name: declared.name }, entry),
                                ...fields
                                    .filter(({ definition, found }) => Option.isSome(found) && !adding.has(definition.column.name))
                                    .flatMap(({ definition, recorded, metadata }) => formatStamps(sql, { table, column: Option.some(definition.column.name), name: definition.column.name }, { recorded, identity: metadata })),
                                ...added.flatMap(({ definition }) => definition.comment.statements?.(table, Option.some(definition.column.name)) ?? []),
                            ],
                            concurrent: [
                                ...[...indexed.placed.flatMap(Struct.get('dropped')), ...retired].map(({ name, oid, valid }) => ({
                                    statement: sql`DROP INDEX CONCURRENTLY IF EXISTS ${sql(name)}`,
                                    observed: [sql`SELECT 1 FROM pg_index x WHERE x.indexrelid = ${oid}::oid AND x.indisvalid = ${sql.literal(`${valid}`)}`],
                                })),
                                ...[
                                    ...indexed.placed.filter(Struct.get('missing')).map(({ item }) => item.text(['CONCURRENTLY', 'IF NOT EXISTS'])),
                                    ...indexed.placed.filter(({ item, missing }) => !missing && Option.exists(item.configuration, ({ name }) => drifted.has(name))).map(({ item }) => sql`REINDEX INDEX CONCURRENTLY ${sql(item.name)}`),
                                    ...live.unenforced
                                        .map(relabeled)
                                        .filter((name) => declaredConstraints.has(name))
                                        .map((name) => sql`ALTER TABLE ${table} ALTER CONSTRAINT ${sql(name)} ENFORCED`),
                                    ...validated.map((name) => sql`ALTER TABLE ${table} VALIDATE CONSTRAINT ${sql(name)}`),
                                ].map((statement) => ({ statement, observed: [] })),
                            ],
                            undeclared: {
                                indexes: undeclared.map(Struct.get('name')),
                                references: links.foreign.map(({ columns, target }) => ({ table: declared.name, columns: Array.map(columns, entry.renamed), target: resolved.resolveTarget(target).name })),
                            },
                        });
                    },
                }),
            );
            const concurrent = altered.flatMap(Struct.get('concurrent'));
            return yield* resolved.plan({
                populated,
                preamble,
                findings: [],
                replaced: [],
                drifted: ({ declared }, field) => Option.zipWith(Record.get(staged, declared.name), field.found, (target, found) => target.hasColumnDrift(found, field)).pipe(Option.getOrElse(Function.constFalse)),
                opening: [
                    ...environment.absent.map((name) => sql`CREATE EXTENSION IF NOT EXISTS ${sql(name)}`),
                    ...environment.configurations.filter(({ configured }) => !configured).map(({ name, configuration }) => sql`CREATE TEXT SEARCH CONFIGURATION ${sql(name)} (COPY = ${sql.literal(configuration)})`),
                    ...environment.configurations.flatMap(({ name, drift }) =>
                        drift.map(({ tokens, dictionaries }) => sql`ALTER TEXT SEARCH CONFIGURATION ${sql(name)} ${sql.literal(Option.match(dictionaries, { onSome: (values) => `ALTER MAPPING FOR ${tokens.join(', ')} WITH ${values.join(', ')}`, onNone: () => `DROP MAPPING IF EXISTS FOR ${tokens.join(', ')}` }))}`),
                    ),
                ],
                statements: [
                    ...altered.flatMap(Struct.get('renames')),
                    ...resolved.created.flatMap((created) => {
                        const deferredNames = new Set(created.deferred.map(Struct.get('name')));
                        return [
                            created.create({ inline: ({ name }) => !deferredNames.has(name) }),
                            ...created.comments,
                            ...created.indexes.map(({ text }) => text([])),
                            ...accessControl({ ...created, previousIdentifier: (labels) => identifier([created.declared.name, ...labels]) }, { grants: {}, rls: false, force: false, policies: [] }, []),
                        ];
                    }),
                    ...resolved.created.flatMap(({ table, deferred }) => deferred.map((link) => sql`ALTER TABLE ${table} ADD ${formatConstraint(sql, link.name, link.text)}`)),
                    ...altered.flatMap(Struct.get('statements')),
                ],
                concurrent: concurrent.map(Struct.get('statement')),
                concurrently: Effect.when(
                    Effect.gen(function* () {
                        const session = [...timeouts, { name: 'search_path', value: environment.path }];
                        const names = session.map(Struct.get('name'));
                        const run = runOnConnection(yield* sql.reserve);
                        yield* Effect.acquireRelease(run(sql`SELECT set_config(setting.name, setting.value, false) FROM unnest(${names}::text[], ${session.map(Struct.get('value'))}::text[]) AS setting(name, value)`), () =>
                            sql`SELECT set_config(name, reset_val, false) FROM pg_settings WHERE name = ANY(${names}::text[])`.pipe(run, ignoreConnectionError),
                        );
                        yield* acquireAdvisoryLock(sql, run);
                        return yield* Effect.forEach(concurrent, (step) => step.statement.pipe(run, Effect.when(Effect.map(Effect.forEach(step.observed, run), Array.every(Array.isReadonlyArrayNonEmpty)))), { discard: true });
                    }).pipe(Effect.scoped),
                    Effect.succeed(Array.isReadonlyArrayNonEmpty(concurrent)),
                ),
                undeclared: { indexes: altered.flatMap(({ undeclared }) => undeclared.indexes), references: altered.flatMap(({ undeclared }) => undeclared.references) },
            });
        }),
        exclusive: (sql, effect) => (singleConnection ? acquireAdvisoryLock(sql, (statement) => statement.unprepared) : Effect.flatMap(sql.reserve, (connection) => acquireAdvisoryLock(sql, runOnConnection(connection)))).pipe(Effect.andThen(effect), Effect.scoped),
        rows: {
            element: (sql, { kind }, text) => columnStorage[kind].element(sql, text),
            valueSource: (sql, body) => sql`jsonb_array_elements_text(${body}) e(value)`,
            read: (sql, { name, stringEncoded }, scope) => (stringEncoded ? sql`${scope}${sql(name)}::text AS ${sql(name)}` : sql`${scope}${sql(name)}`),
            streaming: true,
            insert: (context, body) => context.batch(writes).insertInto(body, context.projection()),
        },
    }).pipe(
        Context.add(Engine.Writes, writes),
        Context.add(
            Engine.Search,
            Effect.fnUntraced(function* ({ sql, table, prefix, keys, projection, aliases }, { searchable, text, pattern, marks, limit }) {
                const body = textSearchDocument(sql, searchable);
                const plan = Table.Tokenizer.$match(searchable.tokenizer, {
                    Trigram: () => ({
                        score: Effect.provideService(extension, SqlClient.SqlClient, sql).pipe(Effect.map((namespace) => sql`${sql.literal(namespace)}.word_similarity(${text}, ${body})`)),
                        source: table,
                        filter: sql`(${body}) ILIKE ${pattern} AND (${sql.or(searchable.columns.map(({ name }) => sql`${sql(name)} ILIKE ${pattern}`))})`,
                        mark: (part: string, open: string, close: string) => sql`regexp_replace(${sql(part)}, ${`***=${text}`}, ${`${open.replaceAll('\\', String.raw`\\`)}\\&${close.replaceAll('\\', String.raw`\\`)}`}, 'gi')`,
                    }),
                    Words: (words) => {
                        const dictionary = sql.literal(Reconciliation.literal(textSearchConfig(words)));
                        return {
                            score: Effect.succeed(sql`ts_rank(${body}, q)`),
                            source: sql`${table} CROSS JOIN plainto_tsquery(${dictionary}, ${text}) q`,
                            filter: sql`${body} @@ q`,
                            mark: (part: string, open: string, close: string) => sql`ts_headline(${dictionary}, ${sql(part)}, q, ${`StartSel="${open.replaceAll('"', '""')}", StopSel="${close.replaceAll('"', '""')}", HighlightAll=true`})`,
                        };
                    },
                });
                const score = yield* plan.score;
                const marked = Option.match(marks, {
                    onNone: () => sql.literal('NULL'),
                    onSome: ({ open, close }) => sql`jsonb_build_object(${sql.csv(searchable.columns.flatMap((entry) => [Reconciliation.literal(entry.name), plan.mark(entry.name, open, close)]))})`,
                });
                return yield* sql`SELECT ${projection()}, ${score} AS ${aliases.rank}, ${marked} AS ${aliases.highlight} FROM ${plan.source} WHERE ${plan.filter} ORDER BY ${aliases.rank} DESC, ${keys(prefix)} LIMIT ${limit}`;
            }),
        ),
        Context.add(Engine.Tenant, (setting, value, effect) =>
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
        ),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { postgresDialect };
