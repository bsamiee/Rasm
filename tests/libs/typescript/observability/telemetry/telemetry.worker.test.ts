import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { BrowserTelemetry } from '@rasm/telemetry/telemetry.browser';
import { Context, Effect, Layer, Metric, Queue } from 'effect';
import { type Headers, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'sends logs, spans and metrics where there is no document, once consent is given',
    Effect.fnUntraced(
        function* () {
            const server = Context.get(yield* Layer.build(layerTest), HttpServer.HttpServer);
            const requests = yield* Queue.unbounded<{ readonly url: string; readonly headers: Headers.Headers; readonly body: string }>();
            yield* HttpServer.serveEffect(
                Effect.gen(function* () {
                    const { url, headers, text } = yield* HttpServerRequest.HttpServerRequest;
                    yield* Queue.offer(requests, { url, headers, body: yield* text });
                    return HttpServerResponse.empty({ status: 200 });
                }),
            ).pipe(Effect.provideService(HttpServer.HttpServer, server));
            const telemetry = BrowserTelemetry.layer({ resource: { serviceName: 'shop' }, loggers: [], consent: false, baseUrl: `${HttpServer.formatAddress(server.address)}/otlp/`, headers: { Authorization: 'Bearer page' }, logs: { headers: { authorization: 'Bearer logs' } }, metrics: { fiberMetrics: false } });
            const record = Effect.fnUntraced(function* (moment: string) {
                yield* Effect.logInfo(`log ${moment}`);
                yield* Effect.withSpan(Effect.void, `span ${moment}`);
                yield* Metric.update(Metric.counter('worker.messages'), 1);
                yield* OtlpExporter.Flusher.use(({ flush }) => flush);
                return yield* Queue.clear(requests);
            });
            const sent = yield* record('before').pipe(Effect.zip(BrowserTelemetry.use(({ enable }) => enable).pipe(Effect.andThen(record('during')))), Effect.provide(telemetry));
            assert.deepStrictEqual(sent[0], []);
            assert.sameDeepMembers(
                sent[1].map(({ url, headers, body }) => [url, headers['authorization'], ...['log during', 'span during', 'worker.messages'].filter((text) => body.includes(text))]),
                [
                    ['/otlp/v1/logs', 'Bearer logs', 'log during'],
                    ['/otlp/v1/traces', 'Bearer page', 'span during'],
                    ['/otlp/v1/metrics', 'Bearer page', 'worker.messages'],
                ],
            );
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
