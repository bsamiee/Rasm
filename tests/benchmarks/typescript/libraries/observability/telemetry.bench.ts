import { readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, ByteSize, Chunk, ConfigProvider, Effect, FileSystem, Layer, Number, Record, Ref, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPAN_COUNTS = Array.make(100, 10_000);
const RECORD_COUNTS = Array.make(10_000, 1_000_000);
const ROUTES = ['/v1/artifacts', '/v1/artifacts/:id', '/v1/builds', '/v1/builds/:id/logs', '/v1/health'];
const PROTOCOLS = { 'http/protobuf': 'application/x-protobuf', 'http/json': 'application/json' };
const ROTATION = { size: ByteSize.mebibytes(4), backups: 2 };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/telemetry', () => {
    it.for(Record.toEntries(PROTOCOLS))('%s OTLP span export', ([protocol, contentType], { bench, random }) =>
        Effect.gen(function* () {
            const sent = Ref.makeUnsafe(Chunk.empty<{ readonly contentType: string | undefined; readonly bytes: number }>());
            const context = yield* Layer.build(
                OtlpTelemetry.layerFromConfig({ sinks: [], resource: { serviceName: 'artifact-api' } }).pipe(
                    Layer.provide(
                        Layer.succeed(
                            HttpClient.HttpClient,
                            HttpClient.make((request) =>
                                Ref.update(sent, Chunk.append(request.body._tag === 'Uint8Array' ? { contentType: request.body.contentType, bytes: request.body.body.length } : { contentType: undefined, bytes: 0 })).pipe(
                                    Effect.as(HttpClientResponse.fromWeb(request, new Response(null, { status: 200 }))),
                                ),
                            ),
                        ),
                    ),
                    Layer.provide(ConfigProvider.layer(ConfigProvider.fromEnv({ env: { OTEL_TRACES_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test', OTEL_EXPORTER_OTLP_PROTOCOL: protocol, OTEL_BSP_MAX_QUEUE_SIZE: '16384' } }))),
                ),
            );
            const run = Effect.runPromiseWith(context);
            const rows = Array.map(SPAN_COUNTS, (count) => {
                const source = random.fork(`spans-${protocol}-${count}`);
                const spans = Array.makeBy(count, () => ({ route: source.pick(ROUTES), status: source.pick([200, 200, 200, 201, 304, 404, 500]) }));
                return [
                    BenchmarkCase.async(bench, `otlpTelemetry.export ${count} spans`, {
                        work: () =>
                            run(
                                Effect.gen(function* () {
                                    yield* Ref.set(sent, Chunk.empty());
                                    yield* Effect.forEach(spans, ({ route, status }) => Effect.withSpan(Effect.void, 'http.server.request', { attributes: { 'http.route': route, 'http.response.status_code': status } }), { discard: true });
                                    yield* (yield* OtlpExporter.Flusher).flush;
                                    return Chunk.toReadonlyArray(yield* Ref.get(sent));
                                }),
                            ),
                        validate: (requests) => {
                            assert.isAtLeast(requests.length, 1);
                            assert.deepStrictEqual(Array.dedupe(Array.map(requests, Struct.get('contentType'))), [contentType]);
                            assert.isAbove(Number.sumAll(Array.map(requests, Struct.get('bytes'))), count * 32);
                        },
                        fingerprint: (requests) => Array.dedupe(Array.map(requests, Struct.get('contentType'))),
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('rotating file log writes', ({ bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(layer);
            const run = Effect.runPromiseWith(context);
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()).pipe(Effect.provide(context));
            const rows = Array.map(RECORD_COUNTS, (count) => {
                const source = random.fork(`records-${count}`);
                const records = Array.makeBy(count, (index) => ({ request: `req-${index}`, route: source.pick(ROUTES), status: source.pick([200, 200, 201, 304, 404, 500]), millis: source.int(1, 900) }));
                const path = join(folder, `requests-${count}.log`);
                return [
                    BenchmarkCase.async(bench, `nodeTelemetry.file ${count} records`, {
                        work: () =>
                            run(
                                Effect.forEach(records, (annotations) => Effect.annotateLogs(Effect.logInfo('request served'), annotations), { discard: true }).pipe(
                                    Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'artifact-api' }, file: { path, rotation: ROTATION }, sdk: { metricReaders: [], spanProcessors: [], logRecordProcessors: [] } })),
                                    Effect.as(count),
                                ),
                            ),
                        validate: (written) => {
                            assert.strictEqual(written, count);
                            assert.isAtMost(statSync(path).size, ByteSize.toNumberUnsafe(ROTATION.size));
                            assert.include(readFileSync(path, 'utf8').trimEnd().split('\n').at(-1), `"request":"req-${count - 1}"`);
                        },
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));
});
