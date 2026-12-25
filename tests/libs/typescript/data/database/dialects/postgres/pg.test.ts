import { PgClient } from '@effect/sql-pg';
import { assert, layer } from '@effect/vitest';
import { Database } from '@rasm/database/database';
import { Pg } from '@rasm/database/dialects/postgres/pg';
import { Table } from '@rasm/database/schema/table';
import manifest from '@rasm/testing/package.json' with { type: 'json' };
import { PostgreSqlContainer, type StartedPostgreSqlContainer } from '@testcontainers/postgresql';
import { Array, Cause, Context, Deferred, Effect, Fiber, Function, Layer, Number, Predicate, Redacted, Ref, Schedule, Schema, Struct } from 'effect';
import { SqlClient, SqlError, type Statement } from 'effect/sql';
import { reconciliationCases } from '#/reconciliation-cases';
import { relationalCases } from '#/relational-cases';

// --- [TYPES] ---------------------------------------------------------------------------

const parents = Table.make('parents', { id: Schema.String, label: Schema.String });
const children = Table.make('children', { id: Schema.String, parentId: Schema.String, rank: Schema.Int }, { references: [{ columns: ['parentId'], table: parents, onDelete: 'CASCADE' }] });
const lookups = Table.make('lookups', { id: Schema.String, label: Schema.String });
const indexedLookups = Table.make('lookups', lookups.schema.fields, { indexes: [{ columns: ['label'] }] });
const lookupsWithNote = Table.make('lookups', { ...lookups.schema.fields, note: Schema.NullOr(Schema.String) });
const ledgers = Table.make('ledgers', { id: Schema.String, tenant: Schema.String, amount: Schema.Int }, { tenant: { column: 'tenant', setting: 'app.tenant' } });
const books = Table.make('books', ledgers.schema.fields, { renamedFrom: 'ledgers', tenant: { column: 'tenant', setting: 'app.tenant' } });
const tickets = Table.make('tickets', { id: Schema.String, state: Schema.Literals(['open', 'closed']) }, { previousNames: { state: 'status' } });
class TestDatabase extends Context.Service<TestDatabase, { readonly configFor: (username: string, password: string) => PgClient.PgClientConfig; readonly name: string }>()('@rasm/test-database/dialects/postgres/pg.test/TestDatabase') {}
class Postgres extends Context.Service<Postgres, { readonly container: StartedPostgreSqlContainer; readonly admin: SqlClient.SqlClient; readonly created: Ref.Ref<number> }>()('@rasm/test-database/dialects/postgres/pg.test/Postgres') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fault = (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'code') ? error.reason.cause.code : error);
const waitUntil = (awaited: string, condition: Statement.Fragment) =>
    SqlClient.SqlClient.use((sql) => Effect.repeat(sql`SELECT 1 WHERE ${condition}`, { until: Array.isReadonlyArrayNonEmpty, schedule: Schedule.spaced('10 millis') })).pipe(
        Effect.timeoutOrElse({ duration: '30 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, `${awaited} never came within 30 seconds`)) }),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const privileges = ['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE'] as const;
const server = Effect.gen(function* () {
    const container = yield* Effect.acquireDisposable(Effect.promise(() => new PostgreSqlContainer(manifest.nx.metadata.docker.images.postgres).withCommand(['postgres', '-c', 'fsync=off', '-c', 'synchronous_commit=off', '-c', 'full_page_writes=off']).withTmpFs({ '/var/lib/postgresql': 'rw' }).start()));
    const admin = Context.get(yield* Layer.build(PgClient.layer({ url: Redacted.make(container.getConnectionUri()) })), SqlClient.SqlClient);
    return { container, admin, created: yield* Ref.make(0) };
}).pipe(Layer.effect(Postgres));
const freshDatabase = Layer.unwrap(
    Effect.gen(function* () {
        const { container, admin, created } = yield* Postgres;
        const name = `test_${yield* Ref.updateAndGet(created, Number.increment)}`;
        const configFor = (username: string, password: string) => ({ host: container.getHost(), port: container.getPort(), database: name, username, password: Redacted.make(password) });
        yield* Effect.acquireRelease(admin`CREATE DATABASE ${admin(name)}`, () => Effect.orDie(admin`DROP DATABASE ${admin(name)} WITH (FORCE)`));
        return Layer.merge(Pg.layer(configFor(container.getUsername(), container.getPassword())), Layer.succeed(TestDatabase, { name, configFor }));
    }),
);
const createRole = Effect.fnUntraced(function* (label: string) {
    const [sql, { name, configFor }] = yield* Effect.all([SqlClient.SqlClient, TestDatabase]);
    const role = `${name}_${label}`;
    yield* Effect.acquireRelease(sql`CREATE ROLE ${sql(role)} LOGIN PASSWORD ${sql.literal(`'${role}'`)}`, () => sql`DROP OWNED BY ${sql(role)}`.pipe(Effect.andThen(sql`DROP ROLE ${sql(role)}`), Effect.orDie));
    return { role, client: Pg.layer(configFor(role, role)) };
});

const lockTable = Effect.fnUntraced(function* (relation: string) {
    const [{ configFor }, { container }] = yield* Effect.all([TestDatabase, Postgres]);
    const [locked, released] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
    yield* SqlClient.SqlClient.use((holder) => holder.withTransaction(holder`LOCK TABLE ${holder.literal(relation)} IN ACCESS EXCLUSIVE MODE`.pipe(Effect.andThen(Deferred.succeed(locked, undefined)), Effect.andThen(Deferred.await(released))))).pipe(
        Effect.provide(Pg.layer({ ...configFor(container.getUsername(), container.getPassword()), applicationName: relation })),
        Effect.forkScoped,
    );
    yield* Deferred.await(locked);
    return released;
});
const unique = Effect.exit(SqlClient.SqlClient.use((sql) => sql`CREATE UNIQUE INDEX CONCURRENTLY lookups_label ON lookups (label)`));
const builds = [
    { label: 'builds an index added to a stored table', labels: ['one', 'two'], arranged: Effect.void, before: [] },
    { label: 'replaces a valid index of another shape', labels: ['one', 'two'], arranged: unique, before: [{ valid: 'true', unique: 'true' }] },
    { label: 'replaces an invalid index a failed build left', labels: ['same', 'same'], arranged: unique, before: [{ valid: 'false', unique: 'true' }] },
] as const;

const handWrittenChecks = [
    { label: 'keeps a check that says the same in other words', check: "(status)::text = ANY ((ARRAY['open', 'closed'])::text[])", isReused: true },
    { label: 'replaces a check that lists another value', check: "status IN ('open', 'closed', 'held')", isReused: false },
    { label: 'replaces a check that compares by another operator', check: "status NOT IN ('open', 'closed')", isReused: false },
];

// --- [TESTS] ---------------------------------------------------------------------------

layer(server, { excludeTestServices: true, concurrent: true })('PostgreSQL', (shared) =>
    shared.layer(freshDatabase, { buildPerTest: true })('in a fresh database', (it) => {
        relationalCases.register(it, { fault, unique: '23505', reference: '23503', isolated: 4 });

        it.effect.prop('keeps each value under its column and settles in one reconcile through any releases', reconciliationCases.releases.arbitraries, reconciliationCases.releases.run(Function.identity), { arbitrary: { runs: 24, concurrency: 4 } });

        it.effect.each(builds)(
            '$label once across concurrent reconciles, outside the transaction and with no deadlock',
            Effect.fnUntraced(function* ({ labels, arranged, before }) {
                const sql = yield* SqlClient.SqlClient;
                const database = Database.make({ tables: [indexedLookups] });
                const indexes = sql`SELECT x.indisvalid::text AS valid, x.indisunique::text AS unique FROM pg_index x WHERE x.indrelid = 'lookups'::regclass AND NOT x.indisprimary`;
                yield* Database.make({ tables: [lookups] }).reconcile();
                const seeds = Array.map(labels, (label, index) => ({ id: `${index}`, label }));
                yield* lookups.insert(seeds);
                yield* arranged;
                const seeded = yield* indexes;
                yield* sql`CREATE TABLE built (tag text NOT NULL, identity text NOT NULL)`;
                yield* sql`CREATE FUNCTION logged() RETURNS event_trigger LANGUAGE plpgsql AS 'BEGIN INSERT INTO built (tag, identity) SELECT c.command_tag, c.object_identity FROM pg_event_trigger_ddl_commands() c WHERE c.object_type = ''index'' AND c.schema_name = current_schema(); END'`;
                yield* sql`CREATE EVENT TRIGGER logged ON ddl_command_end WHEN TAG IN ('CREATE INDEX') EXECUTE FUNCTION logged()`;
                const results = yield* Effect.all(database.reconcile().pipe(Effect.result, Array.replicate(4)), { concurrency: 'unbounded' });
                assert.deepStrictEqual<unknown>(
                    {
                        seeded,
                        raised: Array.map(Array.getFailures(results), fault),
                        deadlocks: yield* sql`SELECT d.deadlocks::int AS deadlocks FROM pg_stat_database d WHERE d.datname = current_database()`,
                        built: yield* sql`SELECT tag, identity FROM built`,
                        indexes: yield* indexes,
                        pending: yield* Effect.map(database.plan(), Struct.pick(['statements', 'concurrent'])),
                    },
                    { seeded: before, raised: [], deadlocks: [{ deadlocks: 0 }], built: [{ tag: 'CREATE INDEX', identity: 'public.lookups_label' }], indexes: [{ valid: 'true', unique: 'false' }], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect(
            'enforces row-level tenant isolation across roles and renames tenant policies when the table is renamed',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const runtime = yield* createRole('runtime');
                const north = { id: 'a', tenant: 'north', amount: 1 };
                const south = { id: 'b', tenant: 'south', amount: 2 };
                yield* Database.make({ tables: [ledgers] }).reconcile({ applicationRole: runtime.role });
                const observed = yield* Effect.all({
                    inserted: Effect.forEach([north, south], (row) => ledgers.withTenant(row.tenant, ledgers.insert([row]))),
                    crossed: ledgers.withTenant(north.tenant, ledgers.insert([{ id: 'c', tenant: south.tenant, amount: 3 }])).pipe(Effect.flip, Effect.map(fault)),
                    north: ledgers.withTenant(north.tenant, ledgers.select({ amount: [1, 2] })),
                    south: ledgers.withTenant(south.tenant, ledgers.select({ amount: [1, 2] })),
                    unscoped: ledgers.select({ amount: [1, 2] }),
                }).pipe(Effect.provide(runtime.client));
                yield* Database.make({ tables: [books] }).reconcile({ applicationRole: runtime.role });
                const renamed = yield* books.withTenant(north.tenant, books.select({ amount: [1, 2] })).pipe(Effect.provide(runtime.client));
                const policies = yield* sql`SELECT polname AS name FROM pg_policy WHERE polrelid = 'books'::regclass ORDER BY polname`;
                assert.deepStrictEqual(
                    { observed, renamed, policies, secured: yield* sql`SELECT c.relrowsecurity::text AS enabled, c.relforcerowsecurity::text AS forced FROM pg_class c WHERE c.oid = 'books'::regclass` },
                    { observed: { inserted: [[north], [south]], crossed: '42501', north: [north], south: [south], unscoped: [] }, renamed: [north], policies: [{ name: 'books_tenant' }], secured: [{ enabled: 'true', forced: 'true' }] },
                );
            }),
        );

        it.effect(
            'grants the runtime role row reads and writes and the reader role reads when a migrator reconciles',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const [runtime, reader] = yield* Effect.all([createRole('runtime'), createRole('reader')]);
                const readPrivileges = (role: string) => Effect.forEach(privileges, (privilege) => sql`SELECT has_table_privilege(${role}, 'lookups', ${privilege})::text AS granted`).pipe(Effect.map((rows) => rows.flat().map(Struct.get('granted'))));
                yield* Layer.build(Database.make({ tables: [lookups], readerRole: reader.role }).layer(runtime.client, { migrator: Layer.succeed(SqlClient.SqlClient, sql) }));
                assert.deepStrictEqual(yield* Effect.all({ runtime: readPrivileges(runtime.role), reader: readPrivileges(reader.role) }), { runtime: ['true', 'true', 'true', 'true', 'false'], reader: ['true', 'false', 'false', 'false', 'false'] });
            }),
        );

        it.effect(
            'stops with a lock timeout while another session locks a table it must change, changing nothing',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Database.make({ tables: [lookups] }).reconcile();
                const released = yield* lockTable('lookups');
                const blocked = yield* Effect.flip(Database.make({ tables: [lookupsWithNote], timeouts: { lock: '100 millis', transaction: '1 minute' } }).reconcile());
                yield* Deferred.succeed(released, undefined);
                const names = yield* sql`SELECT a.attname AS name FROM pg_attribute a WHERE a.attrelid = 'lookups'::regclass AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum`;
                assert.deepStrictEqual({ fault: fault(blocked), columns: names.map(Struct.get('name')) }, { fault: '55P03', columns: ['id', 'label'] });
            }),
        );

        it.effect(
            'waits past its lock limit behind a concurrent reconcile that waits within its own, as the wait queues no other session',
            Effect.fnUntraced(function* () {
                const [sql, { configFor }, { container }] = yield* Effect.all([SqlClient.SqlClient, TestDatabase, Postgres]);
                yield* Database.make({ tables: [lookups] }).reconcile();
                const released = yield* lockTable('lookups');
                const patient = yield* Database.make({ tables: [lookups] })
                    .reconcile()
                    .pipe(Effect.result, Effect.forkScoped);
                yield* waitUntil('reconcile waiting on lookups lock', sql`EXISTS (SELECT 1 FROM pg_locks l JOIN pg_database d ON d.oid = l.database WHERE d.datname = current_database() AND l.relation = 'lookups'::regclass AND NOT l.granted)`);
                const brief = yield* Database.make({ tables: [lookups], timeouts: { lock: '100 millis', transaction: '1 minute' } })
                    .reconcile()
                    .pipe(Effect.result, Effect.provide(Pg.layer({ ...configFor(container.getUsername(), container.getPassword()), applicationName: 'brief' })), Effect.forkScoped);
                yield* Effect.raceFirst(brief.pipe(Fiber.join, Effect.asVoid), waitUntil('brief reconcile idling past its lock limit', sql`EXISTS (SELECT 1 FROM pg_stat_activity a WHERE a.datname = current_database() AND a.application_name = 'brief' AND a.state = 'idle' AND a.query <> '')`));
                yield* Deferred.succeed(released, undefined);
                const results = yield* Effect.all([Fiber.join(patient), Fiber.join(brief)]);
                assert.deepStrictEqual<unknown>({ raised: Array.map(Array.getFailures(results), fault), pending: yield* Effect.map(Database.make({ tables: [lookups] }).plan(), Struct.pick(['statements', 'concurrent'])) }, { raised: [], pending: { statements: [], concurrent: [] } });
            }),
        );

        it.effect(
            'builds an index past its lock limit while a concurrent reconcile waits behind the build, as the build waits on no peer',
            Effect.fnUntraced(function* () {
                const [sql, { configFor }, { container }] = yield* Effect.all([SqlClient.SqlClient, TestDatabase, Postgres]);
                const waited = (relation: string) => sql`EXISTS (SELECT 1 FROM pg_locks l JOIN pg_database d ON d.oid = l.database WHERE d.datname = current_database() AND l.relation = ${relation}::regclass AND NOT l.granted)`;
                yield* Database.make({ tables: [lookups] }).reconcile();
                yield* Effect.all([sql`CREATE SCHEMA gates`, sql`CREATE TABLE gates.gate (id text)`, sql`CREATE TABLE other (id text NOT NULL PRIMARY KEY)`], { discard: true });
                yield* sql`CREATE FUNCTION gated() RETURNS event_trigger LANGUAGE plpgsql AS 'BEGIN IF current_query() LIKE ''CREATE INDEX CONCURRENTLY%'' THEN PERFORM set_config(''lock_timeout'', ''0'', true); LOCK TABLE gates.gate IN SHARE MODE; END IF; END'`;
                yield* sql`CREATE EVENT TRIGGER gated ON ddl_command_start WHEN TAG IN ('CREATE INDEX') EXECUTE FUNCTION gated()`;
                const opened = yield* lockTable('gates.gate');
                const building = yield* Database.make({ tables: [indexedLookups], timeouts: { lock: '100 millis', transaction: '1 minute' } })
                    .reconcile()
                    .pipe(Effect.result, Effect.forkScoped);
                yield* waitUntil('index build waiting on gates.gate', waited('gates.gate'));
                const freed = yield* lockTable('other');
                const queued = yield* Database.make({ tables: [indexedLookups] })
                    .reconcile()
                    .pipe(Effect.result, Effect.provide(Pg.layer({ ...configFor(container.getUsername(), container.getPassword()), applicationName: 'peer' })), Effect.forkScoped);
                yield* waitUntil('peer reconcile waiting behind index build', sql`${waited('other')} OR EXISTS (SELECT 1 FROM pg_stat_activity a WHERE a.datname = current_database() AND a.application_name = 'peer' AND a.state = 'idle' AND a.query <> '')`);
                yield* Deferred.succeed(opened, undefined);
                const buildResult = yield* Fiber.join(building);
                yield* Deferred.succeed(freed, undefined);
                const results = [buildResult, yield* Fiber.join(queued)];
                assert.deepStrictEqual<unknown>(
                    {
                        raised: Array.map(Array.getFailures(results), fault),
                        indexes: yield* sql`SELECT x.indisvalid::text AS valid FROM pg_index x WHERE x.indrelid = 'lookups'::regclass AND NOT x.indisprimary`,
                        pending: yield* Effect.map(Database.make({ tables: [indexedLookups] }).plan(), Struct.pick(['statements', 'concurrent'])),
                    },
                    { raised: [], indexes: [{ valid: 'true' }], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect.each(handWrittenChecks)(
            '$label on a hand-made table whose column it renames',
            Effect.fnUntraced(function* ({ check, isReused }) {
                const sql = yield* SqlClient.SqlClient;
                const checks = sql`SELECT n.oid::text AS oid, pg_get_constraintdef(n.oid) AS definition FROM pg_constraint n WHERE n.conrelid = 'tickets'::regclass AND n.contype = 'c'`;
                const database = Database.make({ tables: [tickets] });
                yield* sql`CREATE TABLE tickets (id text NOT NULL PRIMARY KEY, status text NOT NULL CHECK (${sql.literal(check)}))`;
                const original = yield* checks;
                yield* database.reconcile();
                const adopted = yield* checks;
                assert.deepStrictEqual(
                    { isReused: adopted[0]?.['oid'] === original[0]?.['oid'], definitions: adopted.map(Struct.get('definition')), pending: yield* Effect.map(database.plan(), Struct.pick(['statements', 'concurrent'])) },
                    { isReused, definitions: ["CHECK ((state = ANY (ARRAY['open'::text, 'closed'::text])))"], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect(
            'enforces again a reference constraint someone set NOT ENFORCED',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const database = Database.make({ tables: [parents, children] });
                yield* database.reconcile();
                yield* sql`ALTER TABLE children ALTER CONSTRAINT children_parent_id_fkey NOT ENFORCED`;
                yield* database.reconcile();
                const enforced = yield* sql`SELECT n.conenforced::text AS enforced FROM pg_constraint n WHERE n.conrelid = 'children'::regclass AND n.contype = 'f'`;
                assert.deepStrictEqual({ enforced, pending: yield* Effect.map(database.plan(), Struct.pick(['statements', 'concurrent'])) }, { enforced: [{ enforced: 'true' }], pending: { statements: [], concurrent: [] } });
            }),
        );

        it.effect(
            'reconciles and reads through one client connection outside the pool',
            Effect.fnUntraced(function* () {
                const [{ configFor }, { container }] = yield* Effect.all([TestDatabase, Postgres]);
                const rows = Array.make({ id: 'a', label: 'First' }, { id: 'b', label: 'Second' });
                const read = yield* Effect.andThen(Database.make({ tables: [lookups] }).reconcile(), lookups.insert(rows)).pipe(Effect.andThen(lookups.select()), Effect.provide(Pg.layerConnection(configFor(container.getUsername(), container.getPassword()))));
                assert.deepStrictEqual(read, rows);
            }),
        );

        it.effect(
            'decodes integers past 2^53 as bigint and instants before the common era, and refuses an infinite instant',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const decoded = yield* sql`SELECT 9007199254740993::bigint AS big, 9007199254740991::bigint AS safe, '0044-03-15 12:00:00+00 BC'::timestamptz AS at`;
                const infinite = yield* Effect.flip(sql`SELECT 'infinity'::timestamptz AS at`);
                assert.deepStrictEqual({ decoded, infinite: infinite._tag }, { decoded: [{ big: 9_007_199_254_740_993n, safe: 9_007_199_254_740_991, at: '-000043-03-15T12:00:00.000Z' }], infinite: 'SqlError' });
            }),
        );
    }),
);
