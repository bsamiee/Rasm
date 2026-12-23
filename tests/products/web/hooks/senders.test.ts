import { createHmac, hash } from 'node:crypto';
import { join } from 'node:path';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { startApp } from '@rasm/testing/web/start-app';
import { App } from '@rasm/web-hosting/app';
import { Cause, DateTime, Effect, FileSystem, Layer, Schedule, Schema } from 'effect';
import { HttpBody, HttpClient } from 'effect/http';
import { SqlClient, SqlSchema } from 'effect/sql';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEvent = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));

const digest = (body: string) => hash('sha256', body);

// --- [FIXTURES] ------------------------------------------------------------------------

const sender = { secret: 'tskey-webhook-kExample1CNTRL-0123456789abcdef', header: 'tailscale-webhook-signature', path: '/tailscale', queue: 'tailscale' } as const;

const event = (message: string) => encodeEvent([{ timestamp: '2022-09-21T13:37:51.658918-04:00', version: 1, type: 'test', tailnet: 'example.com', message, data: null }]);
const signed = (at: number, body: string, secret: string = sender.secret) => ({ [sender.header]: [`t=${at}`, createHmac('sha256', secret).update(`${at}.${body}`).digest('hex')].join(',v1=') });
const posted = (body: string, headers: Readonly<Record<string, string>>) => Effect.map(HttpClient.post(sender.path, { headers, body: HttpBody.text(body, 'application/json') }), ({ status }) => status);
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

const receiver = Layer.unwrap(
    Effect.gen(function* () {
        const filename = join(yield* FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped()), 'hooks.sqlite');
        const { client } = yield* startApp({ product: '@rasm/hooks', entry: join(App.bundle.environment, `${App.bundle.entry}.js`), readiness: App.probes.readiness, env: { QUEUE: filename, TAILSCALE_WEBHOOK_SECRET: sender.secret } });
        return client.pipe(Layer.succeed(HttpClient.HttpClient), Layer.merge(SqliteNode.layer({ filename })));
    }),
).pipe(Layer.provide(Layer.merge(layerNodeHttp, layer)));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(receiver, { excludeTestServices: true })('webhook receiver', (methods) => {
    methods.effect.each([
        { label: 'now', offset: 0, secret: sender.secret, status: 204, worked: true },
        { label: '290 seconds ago, inside 5 minutes', offset: -290, secret: sender.secret, status: 204, worked: true },
        { label: '310 seconds ago, past 5 minutes', offset: -310, secret: sender.secret, status: 401, worked: false },
        { label: 'now with another secret', offset: 0, secret: 'tskey-webhook-another', status: 401, worked: false },
    ])(
        'answers a delivery signed $label with $status, and adds to its SQLite queue only a delivery it accepts, worked once',
        Effect.fnUntraced(function* ({ label, offset, secret, status, worked }) {
            const body = yield* event(`delivery ${label}`);
            const now = DateTime.toEpochSeconds(yield* DateTime.now);
            assert.deepStrictEqual(yield* added(posted(body, signed(now + offset, body, secret))), { answered: status, added: worked ? [{ id: digest(body), state: 'completed', attempts: 1 }] : [] });
        }),
    );

    methods.effect(
        'acknowledges a completed delivery again and refuses a changed body carrying its original signature',
        Effect.fnUntraced(function* () {
            const body = yield* event('repeated delivery');
            const changed = yield* event('changed delivery');
            const headers = signed(DateTime.toEpochSeconds(yield* DateTime.now), body);
            const first = yield* added(posted(body, headers));
            assert.deepStrictEqual(first, { answered: 204, added: [{ id: digest(body), state: 'completed', attempts: 1 }] });
            const worked = yield* settled;
            assert.strictEqual(yield* posted(body, headers), 204);
            assert.strictEqual(yield* posted(changed, headers), 401);
            assert.deepStrictEqual(yield* settled, worked);
        }),
    );
});
