import { assert, it } from '@effect/vitest';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { ConfigProvider, Effect, Layer, Metric, Queue } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { when: 'an endpoint alone is stated', env: { OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' }, expected: { '/v1/logs': 'application/x-protobuf', '/v1/metrics': 'application/x-protobuf', '/v1/traces': 'application/x-protobuf' } },
    { when: 'the protocol is http/json', env: { OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test', OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json' }, expected: { '/v1/logs': 'application/json', '/v1/metrics': 'application/json', '/v1/traces': 'application/json' } },
    { when: 'one signal is turned off', env: { OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test', OTEL_METRICS_EXPORTER: 'none' }, expected: { '/v1/logs': 'application/x-protobuf', '/v1/traces': 'application/x-protobuf' } },
    { when: 'no endpoint is stated', env: {}, expected: {} },
])(
    'exports $expected when $when',
    Effect.fnUntraced(function* ({ env, expected }) {
        const requests = yield* Queue.unbounded<Request>();
        const collector = HttpClient.make((request) =>
            HttpClientRequest.toWeb(request).pipe(
                Effect.orDie,
                Effect.flatMap((sent) => Queue.offer(requests, sent)),
                Effect.as(HttpClientResponse.fromWeb(request, new Response())),
            ),
        );
        yield* Effect.logWarning('disk full').pipe(
            Effect.andThen(Metric.update(Metric.counter('jobs.completed'), 1)),
            Effect.withSpan('job'),
            Effect.provide(OtlpTelemetry.layer({ sinks: [], resource: { serviceName: 'sender' } }).pipe(Layer.provide([Layer.succeed(HttpClient.HttpClient, collector), ConfigProvider.layer(ConfigProvider.fromEnv({ env }))]))),
            Effect.provideService(Metric.MetricRegistry, new Map()),
        );
        const sent = yield* Queue.clear(requests);
        assert.deepStrictEqual<Readonly<Record<string, string | null>>>(Object.fromEntries(sent.map(({ url, headers }) => [new URL(url).pathname, headers.get('content-type')])), expected);
    }),
);
