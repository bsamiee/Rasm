import { Buffer } from 'node:buffer';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Array, ByteSize, Chunk, ConfigProvider, Effect, FileSystem, identity, Layer, Number, Record, Ref } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROUTES = ['/v1/artifacts', '/v1/artifacts/:id', '/v1/builds', '/v1/builds/:id/logs', '/v1/health'];
const PROTOCOLS = { 'http/protobuf': 'application/x-protobuf', 'http/json': 'application/json' };
const SPAN = 'http.server.request';
const ROTATION = { size: ByteSize.mebibytes(4), backups: 2 };

// --- [OPERATIONS] ----------------------------------------------------------------------

const spanCount = (requests: readonly { readonly body: Uint8Array }[]) => Number.sumAll(requests.map(({ body }) => Buffer.from(body).toString('latin1').split(SPAN).length - 1));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/telemetry', () => {
    it.for(Record.toEntries(PROTOCOLS))('%s OTLP span export', ([protocol, contentType], { bench, random }) =>
        Effect.gen(function* () {
            const sent = yield* Ref.make(Chunk.empty<{ readonly contentType: string; readonly body: Uint8Array }>());
            const context = yield* Layer.build(
                OtlpTelemetry.layerFromConfig({ sinks: [], resource: { serviceName: 'artifact-api' } }).pipe(
                    Layer.provide(
                        Layer.succeed(
                            HttpClient.HttpClient,
                            HttpClient.make((request) =>
                                (request.body._tag === 'Uint8Array' ? Ref.update(sent, Chunk.append({ contentType: request.body.contentType, body: request.body.body })) : Effect.die(`Unexpected ${request.body._tag} body`)).pipe(Effect.as(HttpClientResponse.fromWeb(request, new Response(null, { status: 200 })))),
                            ),
                        ),
                    ),
                    Layer.provide(ConfigProvider.layer(ConfigProvider.fromEnv({ env: { OTEL_TRACES_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test', OTEL_EXPORTER_OTLP_PROTOCOL: protocol, OTEL_BSP_MAX_QUEUE_SIZE: '16384' } }))),
                ),
            );
            const run = Effect.runPromiseWith(context);
            const inputs = [1000, 10_000].map((count) => {
                const draw = random.fork(`${protocol} spans ${count}`);
                return [count, Array.makeBy(count, () => ({ 'http.route': draw.pick(ROUTES), 'http.response.status_code': draw.pick([200, 200, 200, 201, 304, 404, 500]) }))] as const;
            });
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('OtlpTelemetry.export spans', {
                        work: (spans) =>
                            run(
                                Effect.gen(function* () {
                                    yield* Effect.forEach(spans, (attributes) => Effect.withSpan(Effect.void, SPAN, { attributes }), { discard: true });
                                    yield* OtlpExporter.Flusher.use(({ flush }) => flush);
                                    return Chunk.toReadonlyArray(yield* Ref.getAndSet(sent, Chunk.empty()));
                                }),
                            ),
                        verify: (requests, spans) => {
                            assert.isTrue(requests.every((request) => request.contentType === contentType));
                            assert.strictEqual(spanCount(requests), spans.length);
                        },
                        digest: spanCount,
                        cost: identity,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('log records in rotating files', ({ bench, random }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context<Layer.Success<typeof layer>>());
            const fs = yield* FileSystem.FileSystem;
            const inputs = yield* Effect.forEach([10_000, 100_000], (count) =>
                Effect.map(fs.makeTempDirectoryScoped(), (folder) => {
                    const draw = random.fork(`records ${count}`);
                    return [count, { folder, records: Array.makeBy(count, (index) => ({ request: `req-${index}`, route: draw.pick(ROUTES), status: draw.pick([200, 200, 201, 304, 404, 500]), millis: draw.int(1, 900) })) }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('NodeTelemetry.file records', {
                        work: ({ folder, records }) =>
                            run(
                                Effect.forEach(records, (annotations) => Effect.annotateLogs(Effect.logInfo('request served'), annotations), { discard: true }).pipe(
                                    Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'artifact-api' }, file: { path: join(folder, 'requests.log'), rotation: ROTATION }, sdk: { metricReaders: [], spanProcessors: [], logRecordProcessors: [] } })),
                                ),
                            ),
                        verify: (_, { folder, records }) => {
                            const files = Array.map(readdirSync(folder).toSorted().toReversed(), (name) => readFileSync(join(folder, name), 'utf-8'));
                            const written = files.flatMap((text) => globalThis.Array.from(text.matchAll(/"request":"(?<request>[^"]+)"/gv), ({ groups }) => groups?.['request']));
                            assert.isAtMost(files.length, 1 + ROTATION.backups);
                            assert.isTrue(files.every((text) => Buffer.byteLength(text) <= ByteSize.toNumberUnsafe(ROTATION.size)));
                            assert.deepStrictEqual(
                                written.slice(-10_000),
                                records.slice(-10_000).map(({ request }) => request),
                            );
                        },
                        cost: identity,
                    }),
                ]),
            );
        }).pipe(Effect.provide(layer), Effect.scoped, Effect.runPromise));
});
