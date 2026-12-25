import { join } from 'node:path';
import { BUILD_OUTPUT_ROOT, getWorkerConfigPath } from '@cloudflare/build-output-utils';
import { cloudflare } from '@cloudflare/vite-plugin';
import { Effect, FileSystem, Queue, Record, Schema } from 'effect';
import { HttpClient, HttpClientRequest } from 'effect/http';
import { createLogger, preview } from 'vite';
import { collectLines } from '#/server/collect-lines';

// --- [OPERATIONS] ----------------------------------------------------------------------

const WorkerConfig = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ env: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }), [Schema.Record(Schema.String, Schema.Unknown)]));
const decodeConfig = Schema.decodeEffect(WorkerConfig);
const encodeConfig = Schema.encodeEffect(WorkerConfig);
const decodeAddress = Schema.decodeUnknownEffect(Schema.Struct({ port: Schema.Port }));

const startWorkerd = Effect.fnUntraced(function* ({ root, state, env = {} }: { readonly root: string; readonly state: string; readonly env?: Readonly<Record<string, string>> }) {
    const fs = yield* FileSystem.FileSystem;
    yield* fs.copy(join(root, BUILD_OUTPUT_ROOT), join(state, BUILD_OUTPUT_ROOT), { overwrite: true });
    const file = getWorkerConfigPath(state);
    const config = yield* Effect.flatMap(fs.readFileString(file), decodeConfig);
    yield* Effect.flatMap(encodeConfig({ ...config, env: { ...config.env, ...Record.map(env, (value) => ({ type: 'text', value })) } }), (text) => fs.writeFileString(file, text));
    const { lines } = yield* collectLines(root);
    const collect = (line: string) => {
        Queue.offerUnsafe(lines, line);
    };
    const server = yield* Effect.acquireRelease(
        Effect.promise(() => preview({ root: state, configFile: false, logLevel: 'warn', customLogger: { ...createLogger('silent'), warn: collect, error: collect }, preview: { host: '127.0.0.1', port: 0 }, plugins: [cloudflare({ inspectorPort: false, remoteBindings: false, types: { generate: false } })] })),
        (held) => Effect.promise(() => held.close()).pipe(Effect.ensuring(Queue.end(lines))),
    );
    const { port } = yield* decodeAddress(server.httpServer.address());
    const origin = `http://127.0.0.1:${port}`;
    return { origin, client: HttpClient.mapRequest(yield* HttpClient.HttpClient, HttpClientRequest.prependUrl(origin)), takeLines: Queue.clear(lines) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { startWorkerd };
