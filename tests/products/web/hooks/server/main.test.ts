import { createHmac, hash } from 'node:crypto';
import { globSync } from 'node:fs';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { builtApp } from '@rasm/testing/built-app';
import { startApp } from '@rasm/testing/server/start-app';
import { startWorkerd } from '@rasm/testing/server/start-workerd';
import { App } from '@rasm/web-hosting/app';
import { Cause, Context, DateTime, Effect, FileSystem, Layer, Record, Schedule, Schema, Struct } from 'effect';
import { HttpBody } from 'effect/http';
import { CorePaths } from 'miniflare';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEvent = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));
const decodeItems = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ id: Schema.String, attempts: Schema.Int, completed: Schema.BooleanFromBit })));

const secret = 'tskey-webhook-kExample1CNTRL-0123456789abcdef';
const event = (message: string) => encodeEvent([{ timestamp: '2022-09-21T13:37:51.658918-04:00', version: 1, type: 'test', tailnet: 'example.com', message, data: null }]);
const sign = (timestamp: number, body: string, key = secret) => ({ 'tailscale-webhook-signature': `t=${timestamp},v1=${createHmac('sha256', key).update(`${timestamp}.${body}`).digest('hex')}` });
const worked = (body: string) => [{ id: hash('sha256', body), attempts: 1, completed: true }];

const query = Effect.fnUntraced(function* (file: string, statement: string) {
    const database = yield* Effect.acquireDisposable(Effect.sync(() => new DatabaseSync(file, { timeout: 5000 })));
    return database.prepare(statement).all();
}, Effect.scoped);

// --- [FIXTURES] ------------------------------------------------------------------------

const queues = (folder: string) => Effect.sync(() => globSync(`.cloudflare/state/**/*ClusterDurableQueue/!(metadata).sqlite`, { cwd: folder }).map((file) => join(folder, file)));

const app = builtApp(import.meta.resolve('@rasm/hooks/package.json'));

const hosts = {
    Node: Effect.fnUntraced(function* (folder: string) {
        const file = join(folder, 'hooks.sqlite');
        const { client } = yield* startApp({ outDir: app.outDir, bundle: App.bundle, env: { LOG_LEVEL: 'warning', QUEUE: file, TAILSCALE_WEBHOOK_SECRET: secret } });
        return { client, items: Effect.flatMap(query(file, "SELECT id, attempts, state = 'completed' AS completed FROM effect_queue ORDER BY id"), decodeItems) };
    }),
    workerd: Effect.fnUntraced(function* (folder: string) {
        const { client } = yield* startWorkerd({ root: app.root, state: folder, env: { LOG_LEVEL: 'warning', TAILSCALE_WEBHOOK_SECRET: secret } });
        return {
            client,
            items: Effect.flatMap(
                queues(folder),
                Effect.forEach((file) => query(file, 'SELECT id, attempts, completed FROM queue_items ORDER BY id')),
            ).pipe(Effect.flatMap((rows) => decodeItems(rows.flat()))),
        };
    }),
};

const start = Effect.fnUntraced(function* (host: keyof typeof hosts, folder: string) {
    const { client, items } = yield* hosts[host](folder);
    const settled = items.pipe(Effect.repeat({ until: (rows) => rows.every(({ completed }) => completed), schedule: Schedule.spaced('100 millis') }), Effect.timeoutOrElse({ duration: '10 seconds', orElse: () => new Cause.TimeoutError('Queue holds an incomplete delivery after 10 seconds') }));
    const deliver = Effect.fnUntraced(function* (body: string, headers: Readonly<Record<string, string>>) {
        const known = new Set((yield* settled).map(({ id }) => id));
        const { status } = yield* client.post('/tailscale', { headers, body: HttpBody.text(body, 'application/json') });
        return { status, added: (yield* settled).filter(({ id }) => !known.has(id)) };
    });
    return { client, settled, deliver };
});

const folder = FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped());

class Receiver extends Context.Service<Receiver, Effect.Success<ReturnType<typeof start>>>()('@rasm/test-hooks/server/main.test/Receiver') {
    static readonly layer = (host: keyof typeof hosts) =>
        folder.pipe(
            Effect.flatMap((stateFolder) => start(host, stateFolder)),
            Layer.effect(Receiver),
            Layer.provideMerge([layerNodeHttp, layer]),
        );
}

// --- [TESTS] ---------------------------------------------------------------------------

Struct.keys(hosts).forEach((host) => {
    it.layer(Receiver.layer(host), { excludeTestServices: true, timeout: '1 minute' })(`webhook receiver built for ${host}`, (methods) => {
        methods.effect(
            'answers its probes',
            Effect.fnUntraced(function* () {
                const { client } = yield* Receiver;
                assert.deepStrictEqual(yield* Effect.forEach(Record.values(App.probes), (path) => Effect.map(client.get(path), Struct.get('status'))), [204, 204]);
            }),
        );

        methods.effect.each([
            { label: 'now', offset: 0, key: secret, status: 204 },
            { label: '290 seconds ago, inside 5 minutes', offset: -290, key: secret, status: 204 },
            { label: '310 seconds ago, past 5 minutes', offset: -310, key: secret, status: 401 },
            { label: 'now with another secret', offset: 0, key: 'tskey-webhook-another', status: 401 },
        ])(
            'answers a delivery signed $label with $status, and queues only a delivery it accepts, worked once',
            Effect.fnUntraced(function* ({ label, offset, key, status }) {
                const { deliver } = yield* Receiver;
                const body = yield* event(`delivery ${label}`);
                const timestamp = DateTime.toEpochSeconds(yield* DateTime.now) + offset;
                assert.deepStrictEqual(yield* deliver(body, sign(timestamp, body, key)), { status, added: status === 204 ? worked(body) : [] });
            }),
        );

        methods.effect(
            'acknowledges a completed delivery again and refuses a changed body carrying its original signature',
            Effect.fnUntraced(function* () {
                const { deliver } = yield* Receiver;
                const [body, changed] = yield* Effect.all([event('repeated delivery'), event('changed delivery')]);
                const headers = sign(DateTime.toEpochSeconds(yield* DateTime.now), body);
                assert.deepStrictEqual(yield* Effect.forEach([body, body, changed], (sent) => deliver(sent, headers)), [
                    { status: 204, added: worked(body) },
                    { status: 204, added: [] },
                    { status: 401, added: [] },
                ]);
            }),
        );
    });
});

it.layer(Layer.merge(layerNodeHttp, layer), { excludeTestServices: true })('webhook receiver built for workerd', (methods) => {
    methods.effect(
        'works a delivery left in the queue by a stopped Worker at the next minute',
        Effect.fnUntraced(function* () {
            const stateFolder = yield* folder;
            const body = yield* event('delivery left behind');
            yield* start('workerd', stateFolder).pipe(
                Effect.flatMap(({ deliver }) => Effect.flatMap(DateTime.now, (now) => deliver(body, sign(DateTime.toEpochSeconds(now), body)))),
                Effect.scoped,
            );
            yield* Effect.flatMap(
                queues(stateFolder),
                Effect.forEach((file) => query(file, 'UPDATE queue_items SET completed = 0, attempts = 0, lease_until = NULL, lease_owner = NULL')),
            );
            const { client, settled } = yield* start('workerd', stateFolder);
            const { status } = yield* client.get(CorePaths.SCHEDULED, { urlParams: { cron: '* * * * *' } });
            assert.deepStrictEqual({ status, items: yield* settled }, { status: 200, items: worked(body) });
        }),
    );
});
