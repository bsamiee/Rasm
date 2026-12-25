import { subscribe, unsubscribe } from 'node:diagnostics_channel';
import { Server } from 'node:net';
import { join } from 'node:path';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { App } from '@rasm/web-hosting/app';
import { serveApp } from '@rasm/web-hosting/serve';
import { ConfigProvider, Effect, Fiber, FileSystem, Layer, Schedule, Schema } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpClient, type HttpClientResponse, HttpRouter, HttpServerResponse } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { Workflow } from 'effect/workflow';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStarted = Schema.decodeUnknownEffect(Schema.Struct({ server: Schema.instanceOf(Server) }));
const read = Effect.flatMap(({ text }: HttpClientResponse.HttpClientResponse) => text);
const decodeAddress = Schema.decodeUnknownEffect(Schema.Struct({ port: Schema.Int }));

// --- [FIXTURES] ------------------------------------------------------------------------

const hosting = App.make({ name: 'drawing', env: { NOTES: App.Binding.Kv(), EXPORTS: App.Binding.Workflow() } });

const Export = Workflow.make('Export', { payload: { sheet: Schema.String }, success: Schema.String, idempotencyKey: ({ sheet }) => sheet });

const drawing = serveApp(hosting, ({ NOTES, EXPORTS }) =>
    Layer.mergeAll(
        Export.toLayer(({ sheet }) =>
            SecureRandom.SecureRandom.use((random) => random.uuidV4()).pipe(
                Effect.map((id) => `${sheet} ${id}`),
                Effect.orDie,
            ),
        ),
        HttpRouter.addAll(
            Effect.gen(function* () {
                const services = yield* Effect.context<Layer.Success<typeof NOTES> | Layer.Success<typeof EXPORTS>>();
                const notes = yield* KeyValueStore.KeyValueStore;
                return [
                    HttpRouter.route('POST', '/notes', notes.set('north', 'Quay elevation').pipe(Effect.as(HttpServerResponse.empty()), Effect.orDie)),
                    HttpRouter.route(
                        'GET',
                        '/notes',
                        notes.get('north').pipe(
                            Effect.map((note = '') => HttpServerResponse.text(note)),
                            Effect.orDie,
                        ),
                    ),
                    HttpRouter.route('POST', '/exports', Export.execute({ sheet: 'A-101' }).pipe(Effect.map(HttpServerResponse.text), Effect.provideContext(services))),
                ];
            }),
        ),
    ).pipe(Layer.provide([NOTES, EXPORTS])),
);

const visit = Effect.fnUntraced(function* <A, E, R>(folder: string, requests: (origin: string) => Effect.Effect<A, E, R>) {
    const { promise, resolve } = Promise.withResolvers<unknown>();
    yield* Effect.acquireRelease(
        Effect.sync(() => subscribe('tracing:net.server.listen:asyncEnd', resolve)),
        () => Effect.sync(() => unsubscribe('tracing:net.server.listen:asyncEnd', resolve)),
    );
    const env = { HOST: '127.0.0.1', PORT: '0', NOTES: join(folder, 'notes.sqlite'), EXPORTS: join(folder, 'exports.sqlite') };
    const app = yield* drawing.pipe(Effect.provide(ConfigProvider.layer(ConfigProvider.fromUnknown(env))), Effect.forkScoped);
    return yield* Effect.promise(() => promise).pipe(
        Effect.flatMap(decodeStarted),
        Effect.flatMap(({ server }) => decodeAddress(server.address())),
        Effect.map(({ port }) => `http://127.0.0.1:${port}`),
        Effect.tap((origin) => HttpClient.HttpClient.use((client) => client.pipe(HttpClient.filterStatusOk, HttpClient.retryTransient({ schedule: Schedule.spaced('20 millis') })).get(`${origin}${App.probes.readiness}`))),
        Effect.flatMap(requests),
        Effect.raceFirst(Fiber.join(app)),
    );
}, Effect.scoped);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.merge(layerNodeHttp, layer), { excludeTestServices: true })('Node server', (methods) => {
    methods.effect(
        'keeps key-value entries and the result of a finished workflow in its volume across a restart',
        Effect.fnUntraced(function* () {
            vi.stubEnv('LOG_LEVEL', 'warning');
            const folder = yield* FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped());
            const first = yield* visit(folder, (origin) => Effect.andThen(HttpClient.post(`${origin}/notes`), read(HttpClient.post(`${origin}/exports`))));
            const again = yield* visit(folder, (origin) => Effect.all([read(HttpClient.get(`${origin}/notes`)), read(HttpClient.post(`${origin}/exports`))]));
            assert.match(first, /^A-101 [\d\-a-f]{36}$/v);
            assert.deepStrictEqual(again, ['Quay elevation', first]);
        }),
    );
});
