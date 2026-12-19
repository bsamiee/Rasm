import { assert, it } from '@effect/vitest';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { ConfigProvider, Effect, Layer, Metric, Queue, Schema } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { ProtobufDescriptor, ProtobufDescriptorProto, ProtobufMessage } from 'effect/protobuf';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { TYPE_INT32, TYPE_MESSAGE, TYPE_STRING } = ProtobufDescriptorProto.FieldDescriptorProto_Type;
const { LABEL_OPTIONAL, LABEL_REPEATED } = ProtobufDescriptorProto.FieldDescriptorProto_Label;

// --- [MODELS] --------------------------------------------------------------------------

const LogsData = Schema.Struct({ resourceLogs: Schema.Array(Schema.Struct({ scopeLogs: Schema.Array(Schema.Struct({ logRecords: Schema.Array(Schema.Struct({ severityNumber: Schema.Int, body: Schema.Struct({ stringValue: Schema.String }) })) })) })) });

const protocol = ProtobufDescriptor.make([
    { name: 'opentelemetry/proto/common/v1/common.proto', package: 'opentelemetry.proto.common.v1', syntax: 'proto3', message_type: [{ name: 'AnyValue', field: [{ name: 'stringValue', number: 1, label: LABEL_OPTIONAL, type: TYPE_STRING }] }] },
    {
        name: 'opentelemetry/proto/logs/v1/logs.proto',
        package: 'opentelemetry.proto.logs.v1',
        dependency: ['opentelemetry/proto/common/v1/common.proto'],
        syntax: 'proto3',
        message_type: [
            { name: 'LogsData', field: [{ name: 'resourceLogs', number: 1, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.logs.v1.ResourceLogs' }] },
            { name: 'ResourceLogs', field: [{ name: 'scopeLogs', number: 2, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.logs.v1.ScopeLogs' }] },
            { name: 'ScopeLogs', field: [{ name: 'logRecords', number: 2, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.logs.v1.LogRecord' }] },
            {
                name: 'LogRecord',
                field: [
                    { name: 'severityNumber', number: 2, label: LABEL_OPTIONAL, type: TYPE_INT32 },
                    { name: 'body', number: 5, label: LABEL_OPTIONAL, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.common.v1.AnyValue' },
                ],
            },
        ],
    },
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const environment = (env: Record<string, string>) => ConfigProvider.layer(ConfigProvider.fromEnv({ env }));

const fromProtobuf = Effect.fnUntraced(function* (body: Uint8Array) {
    const message = yield* Effect.fromNullishOr((yield* Effect.fromResult(protocol)).getMessage('opentelemetry.proto.logs.v1.LogsData'));
    return yield* ProtobufMessage.decode(message)(body).pipe(Effect.fromResult, Effect.flatMap(Schema.decodeUnknownEffect(LogsData)));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { configured: 'http/json', contentType: 'application/json', decode: (body: Uint8Array) => Schema.decodeEffect(Schema.fromJsonString(LogsData))(new TextDecoder().decode(body)) },
    { configured: 'http/protobuf', contentType: 'application/x-protobuf', decode: fromProtobuf },
    { configured: 'grpc', contentType: 'application/x-protobuf', decode: fromProtobuf },
])(
    'sends logs as $contentType when the protocol is $configured',
    Effect.fnUntraced(function* ({ configured, contentType, decode }) {
        const requests = yield* Queue.unbounded<Request>();
        const collector = HttpClient.make((request) =>
            HttpClientRequest.toWeb(request).pipe(
                Effect.orDie,
                Effect.flatMap((sent) => Queue.offer(requests, sent)),
                Effect.as(HttpClientResponse.fromWeb(request, new Response())),
            ),
        );
        yield* Effect.logWarning('disk full').pipe(
            Effect.andThen(OtlpExporter.Flusher.use(({ flush }) => flush)),
            Effect.provide(
                OtlpTelemetry.layerFromConfig({ sinks: [], resource: { serviceName: 'sender' } }).pipe(
                    Layer.provide([Layer.succeed(HttpClient.HttpClient, collector), environment({ OTEL_LOGS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_LOGS_ENDPOINT: 'https://collector.test/v1/logs', OTEL_EXPORTER_OTLP_PROTOCOL: configured })]),
                ),
            ),
        );
        const sent = yield* Queue.take(requests);
        assert.deepStrictEqual([sent.method, sent.url, sent.headers.get('content-type')], ['POST', 'https://collector.test/v1/logs', contentType]);
        const { resourceLogs } = yield* Effect.promise(() => sent.bytes()).pipe(Effect.flatMap(decode));
        assert.deepInclude(
            resourceLogs.flatMap(({ scopeLogs }) => scopeLogs.flatMap(({ logRecords }) => logRecords)),
            { severityNumber: 13, body: { stringValue: 'disk full' } },
        );
    }),
);

it.effect.each([
    { when: 'OTLP metrics have an endpoint', env: { OTEL_METRICS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' }, option: undefined, enabled: true },
    { when: 'OTLP metrics have an endpoint of their own', env: { OTEL_METRICS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' }, option: undefined, enabled: true },
    { when: 'OTLP metrics have no endpoint', env: { OTEL_METRICS_EXPORTER: 'otlp' }, option: undefined, enabled: false },
    { when: 'the option enables them without an exporter', env: {}, option: true, enabled: true },
    { when: 'the option disables them', env: { OTEL_METRICS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' }, option: false, enabled: false },
    { when: 'a metrics endpoint is set without OTEL_METRICS_EXPORTER', env: { OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' }, option: undefined, enabled: true },
    { when: 'only the shared OTLP endpoint is set without OTEL_METRICS_EXPORTER', env: { OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' }, option: undefined, enabled: false },
    { when: 'OTEL_METRICS_EXPORTER is none', env: { OTEL_METRICS_EXPORTER: 'none', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' }, option: undefined, enabled: false },
])(
    'answers $enabled to fiber metrics when $when',
    Effect.fnUntraced(function* ({ env, option, enabled }) {
        const collector = HttpClient.make((request) => Effect.succeed(HttpClientResponse.fromWeb(request, new Response())));
        const fiberMetrics = yield* Metric.FiberRuntimeMetrics.pipe(Effect.provide(OtlpTelemetry.layerFromConfig({ sinks: [], fiberMetrics: option, resource: { serviceName: 'sender' } }).pipe(Layer.provide([Layer.succeed(HttpClient.HttpClient, collector), environment(env)]))));
        assert.strictEqual(fiberMetrics !== undefined, enabled);
    }),
);

it.effect.each([
    { setting: 'a list with spaces and repeats', env: { OTEL_TRACES_EXPORTER: ' otlp , console,otlp' }, expected: ['otlp', 'console'] },
    { setting: 'a list holding none', env: { OTEL_TRACES_EXPORTER: 'otlp,none' }, expected: [] },
    { setting: 'a disabled SDK', env: { OTEL_TRACES_EXPORTER: 'otlp', OTEL_SDK_DISABLED: 'true' }, expected: [] },
    { setting: 'no list', env: {}, expected: [] },
])(
    'reads the trace exporters from $setting',
    Effect.fnUntraced(function* ({ env, expected }) {
        const { TRACES } = yield* OtlpTelemetry.exporters.pipe(Effect.provide(environment(env)));
        assert.deepStrictEqual(TRACES, expected);
    }),
);

it.effect.each([
    { setting: 'an unset exporter with a valid metrics endpoint', env: { OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' }, expected: ['otlp'] },
    { setting: 'an unset exporter with only the shared OTLP endpoint', env: { OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' }, expected: [] },
    { setting: 'OTEL_METRICS_EXPORTER set to none', env: { OTEL_METRICS_EXPORTER: 'none', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' }, expected: [] },
    { setting: 'a disabled SDK', env: { OTEL_SDK_DISABLED: 'true', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' }, expected: [] },
])(
    'reads the metrics exporters from $setting',
    Effect.fnUntraced(function* ({ env, expected }) {
        const { METRICS } = yield* OtlpTelemetry.exporters.pipe(Effect.provide(environment(env)));
        assert.deepStrictEqual(METRICS, expected);
    }),
);

it.effect(
    'flushes both logs and metrics as protobuf through the shared memoized flusher',
    Effect.fnUntraced(
        function* () {
            const requests = yield* Queue.unbounded<Request>();
            const collector = HttpClient.make((request) =>
                HttpClientRequest.toWeb(request).pipe(
                    Effect.orDie,
                    Effect.flatMap((sent) => Queue.offer(requests, sent)),
                    Effect.as(HttpClientResponse.fromWeb(request, new Response())),
                ),
            );
            const flushed = yield* Effect.logWarning('disk full').pipe(
                Effect.andThen(Metric.update(Metric.counter('jobs.flushed'), 1)),
                Effect.andThen(OtlpExporter.Flusher.use(({ flush }) => flush)),
                Effect.andThen(Queue.clear(requests)),
                Effect.provide(
                    OtlpTelemetry.layerFromConfig({ sinks: [], fiberMetrics: false, resource: { serviceName: 'sender' } }).pipe(
                        Layer.provide([
                            Layer.succeed(HttpClient.HttpClient, collector),
                            environment({ OTEL_LOGS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_LOGS_ENDPOINT: 'https://collector.test/v1/logs', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics', OTEL_EXPORTER_OTLP_PROTOCOL: 'http/protobuf' }),
                        ]),
                    ),
                ),
            );
            assert.sameDeepMembers(
                flushed.map((sent) => [sent.method, sent.url, sent.headers.get('content-type')]),
                [
                    ['POST', 'https://collector.test/v1/logs', 'application/x-protobuf'],
                    ['POST', 'https://collector.test/v1/metrics', 'application/x-protobuf'],
                ],
            );
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
