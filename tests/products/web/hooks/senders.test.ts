import { createHmac, hash } from 'node:crypto';
import { BoundSocket } from 'node:net';
import { join } from 'node:path';
import process from 'node:process';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { PgClient } from '@effect/sql-pg';
import { assert, it } from '@effect/vitest';
import { containers } from '@rasm/testing/containers';
import { outputPath } from '@rasm/testing/output-path';
import { WebApp } from '@rasm/web-hosting/app';
import { PostgreSqlContainer } from '@testcontainers/postgresql';
import { Cause, DateTime, Effect, Layer, Redacted, Schedule, Schema } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest } from 'effect/http';
import { ChildProcess } from 'effect/process';
import { SqlClient, SqlSchema } from 'effect/sql';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sender = { secret: 'tskey-webhook-kExample1CNTRL-0123456789abcdef', header: 'tailscale-webhook-signature', path: '/tailscale', queue: 'tailscale' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const event = (message: string) => Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown))([{ timestamp: '2022-09-21T13:37:51.658918-04:00', version: 1, type: 'test', tailnet: 'example.com', message, data: null }]);
const signed = (at: number, body: string, secret: string = sender.secret) => ({ [sender.header]: [`t=${at}`, createHmac('sha256', secret).update(`${at}.${body}`).digest('hex')].join(',v1=') });
const posted = (body: string, headers: Readonly<Record<string, string>>) => Effect.map(HttpClient.post(sender.path, { headers, body: HttpBody.text(body, 'application/json') }), ({ status }) => status);
const digest = (body: string) => hash('sha256', body);
const settled = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Schema.Struct({ id: Schema.String, state: Schema.String, attempts: Schema.Int, updated: Schema.Unknown }),
    execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT id, state, attempts, updated_at AS updated FROM effect_queue WHERE queue_name = ${sender.queue} ORDER BY id`),
})(undefined).pipe(Effect.repeat({ until: (rows) => rows.every(({ state }) => state === 'completed'), schedule: Schedule.spaced('100 millis') }), Effect.timeoutOrElse({ duration: '10 seconds', orElse: () => new Cause.TimeoutError(`${sender.queue} queue holds an incomplete row after 10 seconds`) }));
const added = Effect.fnUntraced(function* <A, E, R>(post: Effect.Effect<A, E, R>) {
    const known = new Set((yield* settled).map(({ id }) => id));
    const answered = yield* post;
    return { answered, added: (yield* settled).filter(({ id }) => !known.has(id)).map(({ id, state, attempts }) => ({ id, state, attempts })) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const receiver = Layer.unwrap(
    Effect.gen(function* () {
        const bundle = yield* Effect.fromOption(outputPath('@rasm/nx-vite', '@rasm/hooks'), () => new Cause.UnknownError('@rasm/hooks', 'nx.json states no Vite outputPath to run @rasm/hooks from'));
        const [database, port] = yield* Effect.all([
            Effect.acquireDisposable(Effect.promise(() => new PostgreSqlContainer(containers.postgres).start())),
            Effect.sync(() => {
                using socket = new BoundSocket({ host: '127.0.0.1' });
                return socket.address().port;
            }),
        ]);
        const server = yield* ChildProcess.make(process.execPath, [join(bundle, WebApp.bundle.environment, `${WebApp.bundle.entry}.js`)], {
            env: { PORT: `${port}`, POSTGRES_URL: database.getConnectionUri(), TAILSCALE_WEBHOOK_SECRET: sender.secret },
            extendEnv: true,
            stdout: 'ignore',
            stderr: 'ignore',
        });
        const client = HttpClient.mapRequest(yield* HttpClient.HttpClient, HttpClientRequest.prependUrl(`http://127.0.0.1:${port}`));
        const exited = Effect.flatMap(server.exitCode, (code) => new Cause.UnknownError(code, `@rasm/hooks exits ${code} before it answers ${WebApp.probes.readiness}`));
        yield* Effect.timeout(HttpClient.filterStatusOk(client).get(WebApp.probes.readiness), '1 second').pipe(
            Effect.retry({ schedule: Schedule.spaced('100 millis') }),
            Effect.timeoutOrElse({ duration: '30 seconds', orElse: () => new Cause.TimeoutError(`@rasm/hooks answers no ${WebApp.probes.readiness} on port ${port} within 30 seconds`) }),
            Effect.raceFirst(exited),
        );
        return client.pipe(Layer.succeed(HttpClient.HttpClient), Layer.merge(PgClient.layer({ url: Redacted.make(database.getConnectionUri()) })));
    }),
).pipe(Layer.provide([layerNodeHttpOptions({ keepAlive: true }), layer]));

it.layer(receiver, { excludeTestServices: true })('webhook receiver', (methods) => {
    methods.effect.each([
        { label: 'now', offset: 0, secret: sender.secret, status: 204, worked: true },
        { label: '290 seconds ago, inside 5 minutes', offset: -290, secret: sender.secret, status: 204, worked: true },
        { label: '310 seconds ago, past 5 minutes', offset: -310, secret: sender.secret, status: 401, worked: false },
        { label: 'now with another secret', offset: 0, secret: 'tskey-webhook-another', status: 401, worked: false },
    ])(
        'answers a delivery signed $label with $status, and adds to its Postgres queue only a delivery it accepts, worked once',
        Effect.fnUntraced(function* ({ label, offset, secret, status, worked }) {
            const body = yield* event(`delivery ${label}`);
            const now = DateTime.toEpochSeconds(yield* DateTime.now);
            assert.deepStrictEqual(yield* added(posted(body, signed(now + offset, body, secret))), { answered: status, added: worked ? [{ id: digest(body), state: 'completed', attempts: 1 }] : [] });
        }),
    );

    methods.effect(
        'answers a delivery a sender repeats after its work without working it again',
        Effect.fnUntraced(function* () {
            const body = yield* event('repeated delivery');
            const headers = signed(DateTime.toEpochSeconds(yield* DateTime.now), body);
            const first = yield* added(posted(body, headers));
            const worked = (yield* settled).filter(({ id }) => id === digest(body));
            const repeated = yield* added(posted(body, headers));
            assert.deepStrictEqual({ first, repeated, replayed: (yield* settled).filter(({ id }) => id === digest(body)) }, { first: { answered: 204, added: [{ id: digest(body), state: 'completed', attempts: 1 }] }, repeated: { answered: 204, added: [] }, replayed: worked });
        }),
    );
});
