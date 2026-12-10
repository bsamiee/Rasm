import { PgClient } from '@effect/sql-pg';
import { assert } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Pg } from '@rasm/database/dialects/postgres/pg';
import { ReconciliationError } from '@rasm/database/errors';
import { Table } from '@rasm/database/schema/table';
import { containers } from '@rasm/testing/containers';
import { PostgreSqlContainer, type StartedPostgreSqlContainer } from '@testcontainers/postgresql';
import { Array, Cause, Config, Context, Deferred, Duration, Effect, Exit, Fiber, Layer, Number, Option, Predicate, Redacted, Ref, Schedule, Schema, Stream, Struct } from 'effect';
import { SqlClient, SqlError, SqlResolver, type Statement } from 'effect/sql';
import { Store } from '#/reconciling';

// --- [CONSTANTS] -----------------------------------------------------------------------

const fault = (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'code') ? error.reason.cause.code : error);
const privileges = ['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const parents = Table.make('parents', { id: Schema.String, label: Schema.String });
const children = Table.make('children', { id: Schema.String, parentId: Schema.String, rank: Schema.Int }, { references: [{ columns: ['parentId'], table: parents, onDelete: 'CASCADE' }] });
const annotated = Table.make('parents', { ...parents.schema.fields, note: Schema.NullOr(Schema.String) });
const ranked = Table.make('parents', { ...parents.schema.fields, label: Schema.Literals(['Parent', 'Guardian']) }, { retype: ['label'] });
const lookups = Table.make('lookups', { id: Schema.String, label: Schema.String });
const sought = Table.make('lookups', lookups.schema.fields, { indexes: [{ columns: ['label'] }] });
const widened = Table.make('lookups', { ...lookups.schema.fields, note: Schema.NullOr(Schema.String) });
const ledgers = Table.make('ledgers', { id: Schema.String, tenant: Schema.String, amount: Schema.Int }, { tenant: { column: 'tenant', setting: 'app.tenant' } });
const books = Table.make('books', ledgers.schema.fields, { renamedFrom: 'ledgers', tenant: { column: 'tenant', setting: 'app.tenant' } });

// --- [SERVICES] ------------------------------------------------------------------------

class Database extends Context.Service<Database, { readonly connected: (username: string, password: string) => Redacted.Redacted; readonly name: string }>()('@rasm/test-database/postgres.test/Database') {}
class Postgres extends Context.Service<Postgres, { readonly container: StartedPostgreSqlContainer; readonly admin: SqlClient.SqlClient; readonly created: Ref.Ref<number> }>()('@rasm/test-database/postgres.test/Postgres') {
    static readonly layer = Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(Effect.promise(() => new PostgreSqlContainer(containers.postgres).withCommand(['postgres', '-c', 'fsync=off', '-c', 'synchronous_commit=off', '-c', 'full_page_writes=off']).withTmpFs({ '/var/lib/postgresql': 'rw' }).start()));
        const admin = Context.get(yield* Layer.build(PgClient.layer({ url: Redacted.make(container.getConnectionUri()) })), SqlClient.SqlClient);
        return { container, admin, created: yield* Ref.make(0) };
    }).pipe(Layer.effect(Postgres));
    static readonly database = Layer.unwrap(
        Effect.gen(function* () {
            const { container, admin, created } = yield* Postgres;
            const name = `test_${yield* Ref.updateAndGet(created, Number.increment)}`;
            const connected = (username: string, password: string) => Redacted.make(Object.assign(new URL(container.getConnectionUri()), { pathname: name, username, password }).href);
            yield* Effect.acquireRelease(admin`CREATE DATABASE ${admin(name)}`, () => Effect.orDie(admin`DROP DATABASE ${admin(name)} WITH (FORCE)`));
            return Layer.merge(Pg.layer({ url: connected(container.getUsername(), container.getPassword()) }), Layer.succeed(Database, { name, connected }));
        }),
    );
    static readonly role = Effect.fnUntraced(function* (label: string) {
        const [sql, { name, connected }] = yield* Effect.all([SqlClient.SqlClient, Database]);
        const role = `${name}_${label}`;
        yield* Effect.acquireRelease(sql`CREATE ROLE ${sql(role)} LOGIN PASSWORD ${sql.literal(`'${role}'`)}`, () => sql`DROP OWNED BY ${sql(role)}`.pipe(Effect.andThen(sql`DROP ROLE ${sql(role)}`), Effect.orDie));
        return { role, client: Pg.layer({ url: connected(role, role) }) };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const polled = (awaited: string, condition: Statement.Fragment) =>
    SqlClient.SqlClient.use((sql) => Effect.repeat(sql`SELECT 1 WHERE ${condition}`, { until: Array.isReadonlyArrayNonEmpty, schedule: Schedule.spaced('10 millis') })).pipe(
        Effect.timeoutOrElse({ duration: '30 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, `${awaited} never came within 30 seconds`)) }),
    );
const unique = Effect.exit(SqlClient.SqlClient.use((sql) => sql`CREATE UNIQUE INDEX CONCURRENTLY lookups_label ON lookups (label)`));
const builds: readonly { readonly label: string; readonly labels: Array.NonEmptyReadonlyArray<string>; readonly arranged: Effect.Effect<unknown, never, SqlClient.SqlClient>; readonly before: readonly object[]; readonly planned: readonly string[] }[] = [
    { label: 'builds an index added to a stored table', labels: ['one', 'two'], arranged: Effect.void, before: [], planned: ['CREATE INDEX CONCURRENTLY'] },
    { label: 'replaces a valid index of another shape', labels: ['one', 'two'], arranged: unique, before: [{ valid: 'true', unique: 'true' }], planned: ['DROP INDEX CONCURRENTLY', 'CREATE INDEX CONCURRENTLY'] },
    { label: 'replaces an invalid index a failed build left', labels: ['same', 'same'], arranged: unique, before: [{ valid: 'false', unique: 'true' }], planned: ['DROP INDEX CONCURRENTLY', 'CREATE INDEX CONCURRENTLY'] },
];

// --- [COMPOSITION] ---------------------------------------------------------------------

Store.layer(Postgres.layer, Postgres.database)('postgres', (it) => {
    it.effect.each(builds)(
        '$label once across concurrent reconciles, outside the transaction and with no deadlock',
        Effect.fnUntraced(function* ({ labels, arranged, before, planned }) {
            const sql = yield* SqlClient.SqlClient;
            const catalog = Store.declared([sought]);
            const indexes = sql`SELECT x.indisvalid::text AS valid, x.indisunique::text AS unique FROM pg_index x WHERE x.indrelid = 'lookups'::regclass AND NOT x.indisprimary`;
            yield* Catalog.reconcile(Store.declared([lookups]));
            const seeds = Array.map(labels, (label, index) => ({ id: `${index}`, label }));
            yield* Table.insert(lookups, seeds);
            yield* arranged;
            const seeded = yield* indexes;
            yield* sql`CREATE TABLE built (tag text NOT NULL, identity text NOT NULL)`;
            yield* sql`CREATE FUNCTION logged() RETURNS event_trigger LANGUAGE plpgsql AS 'BEGIN INSERT INTO built (tag, identity) SELECT c.command_tag, c.object_identity FROM pg_event_trigger_ddl_commands() c WHERE c.object_type = ''index'' AND c.schema_name = current_schema(); END'`;
            yield* sql`CREATE EVENT TRIGGER logged ON ddl_command_end WHEN TAG IN ('CREATE INDEX') EXECUTE FUNCTION logged()`;
            const pended = yield* Store.pending(catalog);
            const settled = yield* Effect.all(Catalog.reconcile(catalog).pipe(Effect.result, Array.replicate(4)), { concurrency: 'unbounded' });
            assert.deepStrictEqual<unknown>(
                {
                    seeded,
                    planned: { statements: pended.statements, concurrent: pended.concurrent.map((text) => text.split(' ').slice(0, 3).join(' ')) },
                    raised: Array.map(Array.getFailures(settled), fault),
                    deadlocks: yield* sql`SELECT d.deadlocks::int AS deadlocks FROM pg_stat_database d WHERE d.datname = current_database()`,
                    built: yield* Store.stored('built'),
                    indexes: yield* indexes,
                    pending: yield* Store.pending(catalog),
                },
                {
                    seeded: before,
                    planned: { statements: [], concurrent: planned },
                    raised: [],
                    deadlocks: [{ deadlocks: 0 }],
                    built: [{ tag: 'CREATE INDEX', identity: 'public.lookups_label' }],
                    indexes: [{ valid: 'true', unique: 'false' }],
                    pending: { statements: [], concurrent: [] },
                },
            );
        }),
    );

    it.effect(
        'keeps rows when concurrent multi-connection reconciles extend and retype one table',
        Effect.fnUntraced(function* () {
            yield* Catalog.reconcile(Store.declared([parents, children]));
            yield* Table.insert(parents, [{ id: 'p', label: 'Parent' }]);
            yield* Table.insert(children, [{ id: 'a', parentId: 'p', rank: 1 }]);
            const [extended, retyped] = yield* Effect.all([Effect.exit(Catalog.reconcile(Store.declared([annotated, children]))), Effect.exit(Catalog.reconcile(Store.declared([ranked, children])))], { concurrency: 'unbounded' });
            const isExpected = (exit: typeof extended) =>
                Exit.isSuccess(exit) ||
                exit.cause.pipe(
                    Cause.findErrorOption,
                    Option.exists((error) => Schema.is(ReconciliationError)(error) || SqlError.isSqlError(error)),
                );
            assert.deepStrictEqual(
                {
                    settled: Exit.isSuccess(extended) || Exit.isSuccess(retyped),
                    outcomes: [isExpected(extended), isExpected(retyped)],
                    parents: (yield* Store.stored('parents')).map(Struct.pick(['id', 'label'])),
                    children: yield* Store.stored('children'),
                },
                { settled: true, outcomes: [true, true], parents: [{ id: 'p', label: 'Parent' }], children: [{ id: 'a', parentId: 'p', rank: 1 }] },
            );
        }),
    );

    it.effect(
        'enforces row-level tenant isolation across roles and renames tenant policies when the table is renamed',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const runtime = yield* Postgres.role('runtime');
            const [north, south] = [
                { id: 'a', tenant: 'north', amount: 1 },
                { id: 'b', tenant: 'south', amount: 2 },
            ];
            yield* Catalog.reconcile(Store.declared([ledgers]), Option.some(runtime.role));
            const observed = yield* Effect.all({
                written: Effect.forEach([north, south], (row) => Table.withTenant(ledgers, row.tenant, Table.insert(ledgers, [row]))),
                crossed: Table.withTenant(ledgers, north.tenant, Table.insert(ledgers, [{ id: 'c', tenant: south.tenant, amount: 3 }])).pipe(Effect.flip, Effect.map(fault)),
                north: Table.withTenant(ledgers, north.tenant, Table.select(ledgers, { amount: [1, 2] })),
                south: Table.withTenant(ledgers, south.tenant, Table.select(ledgers, { amount: [1, 2] })),
                unscoped: Table.select(ledgers, { amount: [1, 2] }),
            }).pipe(Effect.provide(runtime.client));
            yield* Catalog.reconcile(Store.declared([books]), Option.some(runtime.role));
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
            const [runtime, reader] = yield* Effect.all([Postgres.role('runtime'), Postgres.role('reader')]);
            const held = (role: string) => Effect.forEach(privileges, (privilege) => sql`SELECT has_table_privilege(${role}, 'lookups', ${privilege})::text AS held`).pipe(Effect.map((found) => found.flat().map(Struct.get('held'))));
            yield* Layer.build(Catalog.layer(Catalog.make({ tables: [lookups], reader: reader.role }), runtime.client, Layer.succeed(SqlClient.SqlClient, sql)));
            assert.deepStrictEqual(yield* Effect.all({ runtime: held(runtime.role), reader: held(reader.role) }), { runtime: ['true', 'true', 'true', 'true', 'false'], reader: ['true', 'false', 'false', 'false', 'false'] });
        }),
    );

    it.effect(
        'stops with a lock timeout while another session locks a table it must change, changing nothing',
        Effect.fnUntraced(function* () {
            const [sql, { connected }, { container }] = yield* Effect.all([SqlClient.SqlClient, Database, Postgres]);
            const [locked, released] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            yield* Catalog.reconcile(Store.declared([lookups]));
            yield* SqlClient.SqlClient.use((holder) => holder.withTransaction(holder`LOCK TABLE lookups IN ACCESS EXCLUSIVE MODE`.pipe(Effect.andThen(Deferred.succeed(locked, undefined)), Effect.andThen(Deferred.await(released))))).pipe(
                Effect.provide(Pg.layer({ url: connected(container.getUsername(), container.getPassword()) })),
                Effect.forkScoped,
            );
            yield* Deferred.await(locked);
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
            const [locked, released] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            yield* Catalog.reconcile(Store.declared([lookups]));
            yield* SqlClient.SqlClient.use((holder) => holder.withTransaction(holder`LOCK TABLE lookups IN ACCESS EXCLUSIVE MODE`.pipe(Effect.andThen(Deferred.succeed(locked, undefined)), Effect.andThen(Deferred.await(released))))).pipe(
                Effect.provide(Pg.layer({ url: connected(container.getUsername(), container.getPassword()) })),
                Effect.forkScoped,
            );
            yield* Deferred.await(locked);
            const patient = yield* Catalog.reconcile(Store.declared([lookups])).pipe(Effect.result, Effect.forkScoped);
            yield* polled('reconcile waiting on lookups lock', sql`EXISTS (SELECT 1 FROM pg_locks l JOIN pg_database d ON d.oid = l.database WHERE d.datname = current_database() AND l.relation = 'lookups'::regclass AND NOT l.granted)`);
            const brief = yield* Catalog.reconcile(Catalog.make({ tables: [lookups], timeouts: { lock: '100 millis', transaction: '1 minute' } })).pipe(Effect.result, Effect.provide(Pg.layer({ url: connected(container.getUsername(), container.getPassword()), applicationName: 'brief' })), Effect.forkScoped);
            yield* Effect.raceFirst(brief.pipe(Fiber.join, Effect.asVoid), polled('brief reconcile idling past its lock limit', sql`EXISTS (SELECT 1 FROM pg_stat_activity a WHERE a.datname = current_database() AND a.application_name = 'brief' AND a.state = 'idle' AND a.query <> '')`));
            yield* Deferred.succeed(released, undefined);
            const settled = yield* Effect.all([Fiber.join(patient), Fiber.join(brief)]);
            assert.deepStrictEqual<unknown>({ raised: Array.map(Array.getFailures(settled), fault), pending: yield* Store.pending(Store.declared([lookups])) }, { raised: [], pending: { statements: [], concurrent: [] } });
        }),
    );

    it.effect(
        'builds an index past its lock limit while a concurrent reconcile waits behind the build, as the build waits on no peer',
        Effect.fnUntraced(function* () {
            const [sql, { connected }, { container }] = yield* Effect.all([SqlClient.SqlClient, Database, Postgres]);
            const client = (name: string) => Pg.layer({ url: connected(container.getUsername(), container.getPassword()), applicationName: name });
            const waited = (relation: string) => sql`EXISTS (SELECT 1 FROM pg_locks l JOIN pg_database d ON d.oid = l.database WHERE d.datname = current_database() AND l.relation = ${relation}::regclass AND NOT l.granted)`;
            const holding = Effect.fnUntraced(function* (relation: string) {
                const [locked, released] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
                yield* SqlClient.SqlClient.use((holder) => holder.withTransaction(holder`LOCK TABLE ${holder.literal(relation)} IN ACCESS EXCLUSIVE MODE`.pipe(Effect.andThen(Deferred.succeed(locked, undefined)), Effect.andThen(Deferred.await(released))))).pipe(Effect.provide(client(relation)), Effect.forkScoped);
                yield* Deferred.await(locked);
                return released;
            });
            yield* Catalog.reconcile(Store.declared([lookups]));
            yield* Effect.all([sql`CREATE SCHEMA gates`, sql`CREATE TABLE gates.gate (id text)`, sql`CREATE TABLE other (id text NOT NULL PRIMARY KEY)`], { discard: true });
            yield* sql`CREATE FUNCTION gated() RETURNS event_trigger LANGUAGE plpgsql AS 'BEGIN IF current_query() LIKE ''CREATE INDEX CONCURRENTLY%'' THEN PERFORM set_config(''lock_timeout'', ''0'', true); LOCK TABLE gates.gate IN SHARE MODE; END IF; END'`;
            yield* sql`CREATE EVENT TRIGGER gated ON ddl_command_start WHEN TAG IN ('CREATE INDEX') EXECUTE FUNCTION gated()`;
            const opened = yield* holding('gates.gate');
            const building = yield* Catalog.reconcile(Catalog.make({ tables: [sought], timeouts: { lock: '100 millis', transaction: '1 minute' } })).pipe(Effect.result, Effect.forkScoped);
            yield* polled('index build waiting on gates.gate', waited('gates.gate'));
            const freed = yield* holding('other');
            const queued = yield* Catalog.reconcile(Store.declared([sought])).pipe(Effect.result, Effect.provide(client('peer')), Effect.forkScoped);
            yield* polled('peer reconcile waiting behind index build', sql`${waited('other')} OR EXISTS (SELECT 1 FROM pg_stat_activity a WHERE a.datname = current_database() AND a.application_name = 'peer' AND a.state = 'idle' AND a.query <> '')`);
            yield* Deferred.succeed(opened, undefined);
            const built = yield* Fiber.join(building);
            yield* Deferred.succeed(freed, undefined);
            const settled = [built, yield* Fiber.join(queued)];
            assert.deepStrictEqual<unknown>(
                { raised: Array.map(Array.getFailures(settled), fault), indexes: yield* sql`SELECT x.indisvalid::text AS valid FROM pg_index x WHERE x.indrelid = 'lookups'::regclass AND NOT x.indisprimary`, pending: yield* Store.pending(Store.declared([sought])) },
                { raised: [], indexes: [{ valid: 'true' }], pending: { statements: [], concurrent: [] } },
            );
        }),
    );

    it.effect(
        're-enforces a NOT ENFORCED foreign key constraint during reconciliation',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const catalog = Store.declared([parents, children]);
            yield* Catalog.reconcile(catalog);
            yield* sql`ALTER TABLE children ALTER CONSTRAINT children_parent_id_fkey NOT ENFORCED`;
            const planned = yield* Store.pending(catalog);
            yield* Catalog.reconcile(catalog);
            const enforced = yield* sql`SELECT n.conenforced::text AS enforced FROM pg_constraint n WHERE n.conrelid = 'children'::regclass AND n.contype = 'f'`;
            assert.deepStrictEqual({ hasEnforce: planned.concurrent.some((statement) => statement.includes('ENFORCED')), enforced, pending: yield* Store.pending(catalog) }, { hasEnforce: true, enforced: [{ enforced: 'true' }], pending: { statements: [], concurrent: [] } });
        }),
    );

    it.effect(
        'defers Table.watch invalidation until commit and skips rolled-back transactions over Pg wire',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Store.declared([lookups]));
            const firstSeen = yield* Deferred.make<void>();
            const watcher = yield* Effect.forkChild(
                Table.watch(lookups, {}, { order: ['id'] }).pipe(
                    Stream.tap(() => Deferred.succeed(firstSeen, undefined)),
                    Stream.take(2),
                    Stream.runCollect,
                ),
            );
            yield* Deferred.await(firstSeen);
            const rolled = yield* Effect.flip(sql.withTransaction(Effect.andThen(Table.insert(lookups, [{ id: 'rolled', label: 'No' }]), Effect.fail(new Cause.IllegalArgumentError('abort')))));
            const kept = Array.make({ id: 'a', label: 'First' }, { id: 'b', label: 'Second' });
            yield* sql.withTransaction(Table.insert(lookups, kept));
            const snapshots = yield* Fiber.join(watcher).pipe(Effect.timeoutOption(Duration.seconds(2)));
            assert.deepStrictEqual({ rolled: rolled._tag, snapshots }, { rolled: 'IllegalArgumentError', snapshots: Option.some([[], kept]) });
        }),
    );

    it.effect(
        'connects via Pg.layerConfig, Pg.client.layer, and Pg.client.layerConfig, streams, resolves keys, and rejects non-finite timestamptz',
        Effect.fnUntraced(function* () {
            const [{ connected }, { container }] = yield* Effect.all([Database, Postgres]);
            const kept = Array.make({ id: 'a', label: 'First' }, { id: 'b', label: 'Second' });
            yield* Catalog.reconcile(Store.declared([lookups]));
            yield* Table.insert(lookups, kept);
            const resolver = Table.resolver(lookups);
            const url = connected(container.getUsername(), container.getPassword());
            const configured = Pg.layerConfig(Config.all({ url: Config.succeed(url) }));
            const [streamed, resolved, infinite, fromSingle, fromSingleConfig] = yield* Effect.all([
                Stream.runCollect(Table.stream(lookups, {}, { order: ['id'] })),
                Effect.all([SqlResolver.request({ id: 'a' }, resolver), SqlResolver.request({ id: 'b' }, resolver)], { concurrency: 'unbounded' }),
                SqlClient.SqlClient.use((client) => Effect.flip(client`SELECT 'infinity'::timestamptz AS at`)),
                Effect.andThen(Catalog.reconcile(Store.declared([lookups])), Table.select(lookups, {}, { order: ['id'] })).pipe(Effect.provide(Pg.client.layer({ url }))),
                Table.select(lookups, {}, { order: ['id'] }).pipe(Effect.provide(Pg.client.layerConfig(Config.all({ url: Config.succeed(url) })))),
            ]).pipe(Effect.provide(configured));
            assert.deepStrictEqual({ streamed, resolved, infinite: infinite._tag, fromSingle, fromSingleConfig }, { streamed: kept, resolved: kept, infinite: 'SqlError', fromSingle: kept, fromSingleConfig: kept });
        }),
    );
});
