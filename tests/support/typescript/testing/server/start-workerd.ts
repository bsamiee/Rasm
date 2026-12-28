import { join } from 'node:path';
import { BUILD_OUTPUT_ROOT, getWorkerConfigPath } from '@cloudflare/build-output-utils';
import { cloudflare } from '@cloudflare/vite-plugin';
import { Cause, Effect, FileSystem, Queue, Record, Schema, Scope } from 'effect';
import { HttpClient, HttpClientRequest } from 'effect/http';
import { createLogger, preview } from 'vite';
import { collectLines } from '#/server/collect-lines';

// --- [TYPES] ---------------------------------------------------------------------------

const WorkerConfig = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ env: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) }), [Schema.Record(Schema.String, Schema.Unknown)]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeConfig = Schema.decodeEffect(WorkerConfig);
const encodeConfig = Schema.encodeEffect(WorkerConfig);
const decodeAddress = Schema.decodeUnknownEffect(Schema.Struct({ port: Schema.Port }));

const startWorkerd = Effect.fnUntraced(function* ({ root, state, env = {} }: { readonly root: string; readonly state: string; readonly env?: Readonly<Record<string, string>> }) {
    const fs = yield* FileSystem.FileSystem;
    yield* fs.copy(join(root, BUILD_OUTPUT_ROOT), join(state, BUILD_OUTPUT_ROOT), { overwrite: true });
    const file = getWorkerConfigPath(state);
    const config = yield* Effect.flatMap(fs.readFileString(file), decodeConfig);
    yield* Effect.flatMap(encodeConfig({ ...config, env: { ...config.env, ...Record.map(env, (value) => ({ type: 'text', value })) } }), (text) => fs.writeFileString(file, text));
    const { scope, lines, takeLines, fail } = yield* collectLines(root);
    const collect = (line: string) => {
        Queue.offerUnsafe(lines, line);
    };
    const server = yield* Effect.acquireRelease(
        Effect.tryPromise({
            try: () => preview({ root: state, configFile: false, logLevel: 'warn', customLogger: { ...createLogger('silent'), warn: collect, error: collect }, preview: { host: '127.0.0.1', port: 0 }, plugins: [cloudflare({ inspectorPort: false, remoteBindings: false, types: { generate: false } })] }),
            catch: (error) => new Cause.UnknownError(error, 'could not start the preview'),
        }),
        (held) => Effect.promise(() => held.close()),
    ).pipe(
        Scope.provide(scope),
        Effect.catch(({ message, cause }) => fail(message, cause)),
    );
    const { port } = yield* decodeAddress(server.httpServer.address()).pipe(Effect.catch((error) => fail('has no listening address', error)));
    const origin = `http://127.0.0.1:${port}`;
    return { origin, client: HttpClient.mapRequest(yield* HttpClient.HttpClient, HttpClientRequest.prependUrl(origin)), takeLines };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { startWorkerd };
