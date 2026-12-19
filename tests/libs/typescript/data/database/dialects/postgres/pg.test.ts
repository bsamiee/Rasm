import { PgClient } from '@effect/sql-pg';
import { assert, layer } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Pg } from '@rasm/database/dialects/postgres/pg';
import { Table } from '@rasm/database/schema/table';
import { containerImages } from '@rasm/testing/container-images';
import { PostgreSqlContainer, type StartedPostgreSqlContainer } from '@testcontainers/postgresql';
import { Array, Cause, Context, Deferred, Effect, Fiber, Layer, Number, Option, Predicate, Redacted, Ref, Schedule, Schema, Struct } from 'effect';
import { SqlClient, SqlError, type Statement } from 'effect/sql';
import { relationalCases } from '#/relational-cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const fault = (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'code') ? error.reason.cause.code : error);
const privileges = ['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const parents = Table.make('parents', { id: Schema.String, label: Schema.String });
const children = Table.make('children', { id: Schema.String, parentId: Schema.String, rank: Schema.Int }, { references: [{ columns: ['parentId'], table: parents, onDelete: 'CASCADE' }] });
const lookups = Table.make('lookups', { id: Schema.String, label: Schema.String });
const sought = Table.make('lookups', lookups.schema.fields, { indexes: [{ columns: ['label'] }] });
const widened = Table.make('lookups', { ...lookups.schema.fields, note: Schema.NullOr(Schema.String) });
const ledgers = Table.make('ledgers', { id: Schema.String, tenant: Schema.String, amount: Schema.Int }, { tenant: { column: 'tenant', setting: 'app.tenant' } });
const books = Table.make('books', ledgers.schema.fields, { renamedFrom: 'ledgers', tenant: { column: 'tenant', setting: 'app.tenant' } });

// --- [SERVICES] ------------------------------------------------------------------------

class Database extends Context.Service<Database, { readonly connected: (username: string, password: string) => PgClient.PgClientConfig; readonly name: string }>()('@rasm/test-database/dialects/postgres/pg.test/Database') {}
class Postgres extends Context.Service<Postgres, { readonly container: StartedPostgreSqlContainer; readonly admin: SqlClient.SqlClient; readonly created: Ref.Ref<number> }>()('@rasm/test-database/dialects/postgres/pg.test/Postgres') {}

const server = Effect.gen(function* () {
    const container = yield* Effect.acquireDisposable(Effect.promise(() => new PostgreSqlContainer(containerImages.postgres).withCommand(['postgres', '-c', 'fsync=off', '-c', 'synchronous_commit=off', '-c', 'full_page_writes=off']).withTmpFs({ '/var/lib/postgresql': 'rw' }).start()));
    const admin = Context.get(yield* Layer.build(PgClient.layer({ url: Redacted.make(container.getConnectionUri()) })), SqlClient.SqlClient);
    return { container, admin, created: yield* Ref.make(0) };
}).pipe(Layer.effect(Postgres));
const database = Layer.unwrap(
    Effect.gen(function* () {
        const { container, admin, created } = yield* Postgres;
        const name = `test_${yield* Ref.updateAndGet(created, Number.increment)}`;
        const connected = (username: string, password: string) => ({ host: container.getHost(), port: container.getPort(), database: name, username, password: Redacted.make(password) });
        yield* Effect.acquireRelease(admin`CREATE DATABASE ${admin(name)}`, () => Effect.orDie(admin`DROP DATABASE ${admin(name)} WITH (FORCE)`));
        return Layer.merge(Pg.layer(connected(container.getUsername(), container.getPassword())), Layer.succeed(Database, { name, connected }));
    }),
);
const createRole = Effect.fnUntraced(function* (label: string) {
    const [sql, { name, connected }] = yield* Effect.all([SqlClient.SqlClient, Database]);
    const role = `${name}_${label}`;
    yield* Effect.acquireRelease(sql`CREATE ROLE ${sql(role)} LOGIN PASSWORD ${sql.literal(`'${role}'`)}`, () => sql`DROP OWNED BY ${sql(role)}`.pipe(Effect.andThen(sql`DROP ROLE ${sql(role)}`), Effect.orDie));
    return { role, client: Pg.layer(connected(role, role)) };
});

const holding = Effect.fnUntraced(function* (relation: string) {
    const [{ connected }, { container }] = yield* Effect.all([Database, Postgres]);
    const [locked, released] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
    yield* SqlClient.SqlClient.use((holder) => holder.withTransaction(holder`LOCK TABLE ${holder.literal(relation)} IN ACCESS EXCLUSIVE MODE`.pipe(Effect.andThen(Deferred.succeed(locked, undefined)), Effect.andThen(Deferred.await(released))))).pipe(
        Effect.provide(Pg.layer({ ...connected(container.getUsername(), container.getPassword()), applicationName: relation })),
        Effect.forkScoped,
    );
    yield* Deferred.await(locked);
    return released;
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const polled = (awaited: string, condition: Statement.Fragment) =>
    SqlClient.SqlClient.use((sql) => Effect.repeat(sql`SELECT 1 WHERE ${condition}`, { until: Array.isReadonlyArrayNonEmpty, schedule: Schedule.spaced('10 millis') })).pipe(
        Effect.timeoutOrElse({ duration: '30 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, `${awaited} never came within 30 seconds`)) }),
    );
const unique = Effect.exit(SqlClient.SqlClient.use((sql) => sql`CREATE UNIQUE INDEX CONCURRENTLY lookups_label ON lookups (label)`));
const builds = [
    { label: 'builds an index added to a stored table', labels: ['one', 'two'], arranged: Effect.void, before: [] },
    { label: 'replaces a valid index of another shape', labels: ['one', 'two'], arranged: unique, before: [{ valid: 'true', unique: 'true' }] },
    { label: 'replaces an invalid index a failed build left', labels: ['same', 'same'], arranged: unique, before: [{ valid: 'false', unique: 'true' }] },
] as const;

// --- [TESTS] ---------------------------------------------------------------------------

layer(server, { excludeTestServices: true, concurrent: true })('PostgreSQL', (shared) =>
    shared.layer(database, { buildPerTest: true })('in a fresh database', (it) => {
        relationalCases.register(it, { fault, unique: '23505', reference: '23503', isolated: 4 });

        it.effect.each(builds)(
            '$label once across concurrent reconciles, outside the transaction and with no deadlock',
            Effect.fnUntraced(function* ({ labels, arranged, before }) {
                const sql = yield* SqlClient.SqlClient;
                const catalog = Catalog.make({ tables: [sought] });
                const indexes = sql`SELECT x.indisvalid::text AS valid, x.indisunique::text AS unique FROM pg_index x WHERE x.indrelid = 'lookups'::regclass AND NOT x.indisprimary`;
                yield* Catalog.reconcile(Catalog.make({ tables: [lookups] }));
                const seeds = Array.map(labels, (label, index) => ({ id: `${index}`, label }));
                yield* Table.insert(lookups, seeds);
                yield* arranged;
                const seeded = yield* indexes;
                yield* sql`CREATE TABLE built (tag text NOT NULL, identity text NOT NULL)`;
                yield* sql`CREATE FUNCTION logged() RETURNS event_trigger LANGUAGE plpgsql AS 'BEGIN INSERT INTO built (tag, identity) SELECT c.command_tag, c.object_identity FROM pg_event_trigger_ddl_commands() c WHERE c.object_type = ''index'' AND c.schema_name = current_schema(); END'`;
                yield* sql`CREATE EVENT TRIGGER logged ON ddl_command_end WHEN TAG IN ('CREATE INDEX') EXECUTE FUNCTION logged()`;
                const settled = yield* Effect.all(Catalog.reconcile(catalog).pipe(Effect.result, Array.replicate(4)), { concurrency: 'unbounded' });
                assert.deepStrictEqual<unknown>(
                    {
                        seeded,
                        raised: Array.map(Array.getFailures(settled), fault),
                        deadlocks: yield* sql`SELECT d.deadlocks::int AS deadlocks FROM pg_stat_database d WHERE d.datname = current_database()`,
                        built: yield* sql`SELECT tag, identity FROM built`,
                        indexes: yield* indexes,
                        pending: yield* Effect.map(Catalog.plan(catalog), Struct.pick(['statements', 'concurrent'])),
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
                yield* Catalog.reconcile(Catalog.make({ tables: [ledgers] }), Option.some(runtime.role));
                const observed = yield* Effect.all({
                    written: Effect.forEach([north, south], (row) => Table.withTenant(ledgers, row.tenant, Table.insert(ledgers, [row]))),
                    crossed: Table.withTenant(ledgers, north.tenant, Table.insert(ledgers, [{ id: 'c', tenant: south.tenant, amount: 3 }])).pipe(Effect.flip, Effect.map(fault)),
                    north: Table.withTenant(ledgers, north.tenant, Table.select(ledgers, { amount: [1, 2] })),
                    south: Table.withTenant(ledgers, south.tenant, Table.select(ledgers, { amount: [1, 2] })),
                    unscoped: Table.select(ledgers, { amount: [1, 2] }),
                }).pipe(Effect.provide(runtime.client));
                yield* Catalog.reconcile(Catalog.make({ tables: [books] }), Option.some(runtime.role));
                const renamed = yield* Table.withTenant(books, north.tenant, Table.select(books, { amount: [1, 2] })).pipe(Effect.provide(runtime.client));
                const policies = yield* sql`SELECT polname AS name FROM pg_policy WHERE polrelid = 'books'::regclass ORDER BY polname`;
                assert.deepStrictEqual(
                    { observed, renamed, policies, secured: yield* sql`SELECT c.relrowsecurity::text AS enabled, c.relforcerowsecurity::text AS forced FROM pg_class c WHERE c.oid = 'books'::regclass` },
                    { observed: { written: [[north], [south]], crossed: '42501', north: [north], south: [south], unscoped: [] }, renamed: [north], policies: [{ name: 'books_tenant' }], secured: [{ enabled: 'true', forced: 'true' }] },
                );
            }),
        );

        it.effect(
            'grants the runtime role row reads and writes and the reader role reads when a migrator reconciles',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const [runtime, reader] = yield* Effect.all([createRole('runtime'), createRole('reader')]);
                const held = (role: string) => Effect.forEach(privileges, (privilege) => sql`SELECT has_table_privilege(${role}, 'lookups', ${privilege})::text AS held`).pipe(Effect.map((found) => found.flat().map(Struct.get('held'))));
                yield* Layer.build(Catalog.layer(Catalog.make({ tables: [lookups], reader: reader.role }), runtime.client, Layer.succeed(SqlClient.SqlClient, sql)));
                assert.deepStrictEqual(yield* Effect.all({ runtime: held(runtime.role), reader: held(reader.role) }), { runtime: ['true', 'true', 'true', 'true', 'false'], reader: ['true', 'false', 'false', 'false', 'false'] });
            }),
        );

        it.effect(
            'stops with a lock timeout while another session locks a table it must change, changing nothing',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Catalog.make({ tables: [lookups] }));
                const released = yield* holding('lookups');
                const blocked = yield* Effect.flip(Catalog.reconcile(Catalog.make({ tables: [widened], timeouts: { lock: '100 millis', transaction: '1 minute' } })));
                yield* Deferred.succeed(released, undefined);
                const names = yield* sql`SELECT a.attname AS name FROM pg_attribute a WHERE a.attrelid = 'lookups'::regclass AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum`;
                assert.deepStrictEqual({ fault: fault(blocked), columns: names.map(Struct.get('name')) }, { fault: '55P03', columns: ['id', 'label'] });
            }),
        );

        it.effect(
            'waits past its lock limit behind a concurrent reconcile that waits within its own, as the wait queues no other session',
            Effect.fnUntraced(function* () {
                const [sql, { connected }, { container }] = yield* Effect.all([SqlClient.SqlClient, Database, Postgres]);
                yield* Catalog.reconcile(Catalog.make({ tables: [lookups] }));
                const released = yield* holding('lookups');
                const patient = yield* Catalog.reconcile(Catalog.make({ tables: [lookups] })).pipe(Effect.result, Effect.forkScoped);
                yield* polled('reconcile waiting on lookups lock', sql`EXISTS (SELECT 1 FROM pg_locks l JOIN pg_database d ON d.oid = l.database WHERE d.datname = current_database() AND l.relation = 'lookups'::regclass AND NOT l.granted)`);
                const brief = yield* Catalog.reconcile(Catalog.make({ tables: [lookups], timeouts: { lock: '100 millis', transaction: '1 minute' } })).pipe(Effect.result, Effect.provide(Pg.layer({ ...connected(container.getUsername(), container.getPassword()), applicationName: 'brief' })), Effect.forkScoped);
                yield* Effect.raceFirst(brief.pipe(Fiber.join, Effect.asVoid), polled('brief reconcile idling past its lock limit', sql`EXISTS (SELECT 1 FROM pg_stat_activity a WHERE a.datname = current_database() AND a.application_name = 'brief' AND a.state = 'idle' AND a.query <> '')`));
                yield* Deferred.succeed(released, undefined);
                const settled = yield* Effect.all([Fiber.join(patient), Fiber.join(brief)]);
                assert.deepStrictEqual<unknown>({ raised: Array.map(Array.getFailures(settled), fault), pending: yield* Effect.map(Catalog.plan(Catalog.make({ tables: [lookups] })), Struct.pick(['statements', 'concurrent'])) }, { raised: [], pending: { statements: [], concurrent: [] } });
            }),
        );

        it.effect(
            'builds an index past its lock limit while a concurrent reconcile waits behind the build, as the build waits on no peer',
            Effect.fnUntraced(function* () {
                const [sql, { connected }, { container }] = yield* Effect.all([SqlClient.SqlClient, Database, Postgres]);
                const waited = (relation: string) => sql`EXISTS (SELECT 1 FROM pg_locks l JOIN pg_database d ON d.oid = l.database WHERE d.datname = current_database() AND l.relation = ${relation}::regclass AND NOT l.granted)`;
                yield* Catalog.reconcile(Catalog.make({ tables: [lookups] }));
                yield* Effect.all([sql`CREATE SCHEMA gates`, sql`CREATE TABLE gates.gate (id text)`, sql`CREATE TABLE other (id text NOT NULL PRIMARY KEY)`], { discard: true });
                yield* sql`CREATE FUNCTION gated() RETURNS event_trigger LANGUAGE plpgsql AS 'BEGIN IF current_query() LIKE ''CREATE INDEX CONCURRENTLY%'' THEN PERFORM set_config(''lock_timeout'', ''0'', true); LOCK TABLE gates.gate IN SHARE MODE; END IF; END'`;
                yield* sql`CREATE EVENT TRIGGER gated ON ddl_command_start WHEN TAG IN ('CREATE INDEX') EXECUTE FUNCTION gated()`;
                const opened = yield* holding('gates.gate');
                const building = yield* Catalog.reconcile(Catalog.make({ tables: [sought], timeouts: { lock: '100 millis', transaction: '1 minute' } })).pipe(Effect.result, Effect.forkScoped);
                yield* polled('index build waiting on gates.gate', waited('gates.gate'));
                const freed = yield* holding('other');
                const queued = yield* Catalog.reconcile(Catalog.make({ tables: [sought] })).pipe(Effect.result, Effect.provide(Pg.layer({ ...connected(container.getUsername(), container.getPassword()), applicationName: 'peer' })), Effect.forkScoped);
                yield* polled('peer reconcile waiting behind index build', sql`${waited('other')} OR EXISTS (SELECT 1 FROM pg_stat_activity a WHERE a.datname = current_database() AND a.application_name = 'peer' AND a.state = 'idle' AND a.query <> '')`);
                yield* Deferred.succeed(opened, undefined);
                const built = yield* Fiber.join(building);
                yield* Deferred.succeed(freed, undefined);
                const settled = [built, yield* Fiber.join(queued)];
                assert.deepStrictEqual<unknown>(
                    {
                        raised: Array.map(Array.getFailures(settled), fault),
                        indexes: yield* sql`SELECT x.indisvalid::text AS valid FROM pg_index x WHERE x.indrelid = 'lookups'::regclass AND NOT x.indisprimary`,
                        pending: yield* Effect.map(Catalog.plan(Catalog.make({ tables: [sought] })), Struct.pick(['statements', 'concurrent'])),
                    },
                    { raised: [], indexes: [{ valid: 'true' }], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect(
            'enforces again a reference constraint someone set NOT ENFORCED',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const catalog = Catalog.make({ tables: [parents, children] });
                yield* Catalog.reconcile(catalog);
                yield* sql`ALTER TABLE children ALTER CONSTRAINT children_parent_id_fkey NOT ENFORCED`;
                yield* Catalog.reconcile(catalog);
                const enforced = yield* sql`SELECT n.conenforced::text AS enforced FROM pg_constraint n WHERE n.conrelid = 'children'::regclass AND n.contype = 'f'`;
                assert.deepStrictEqual({ enforced, pending: yield* Effect.map(Catalog.plan(catalog), Struct.pick(['statements', 'concurrent'])) }, { enforced: [{ enforced: 'true' }], pending: { statements: [], concurrent: [] } });
            }),
        );

        it.effect(
            'reconciles and reads through one client connection outside the pool',
            Effect.fnUntraced(function* () {
                const [{ connected }, { container }] = yield* Effect.all([Database, Postgres]);
                const kept = Array.make({ id: 'a', label: 'First' }, { id: 'b', label: 'Second' });
                const read = yield* Effect.andThen(Catalog.reconcile(Catalog.make({ tables: [lookups] })), Table.insert(lookups, kept)).pipe(Effect.andThen(Table.select(lookups)), Effect.provide(Pg.client.layer(connected(container.getUsername(), container.getPassword()))));
                assert.deepStrictEqual(read, kept);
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
