import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { runtimeMetrics } from '@rasm/telemetry/metrics/runtime.node';
import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
import { Array, Config, ConfigProvider, Effect, Exit, FileSystem, Layer, Logger, Metric, Queue, Record, Schema, Struct, Tracer } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpTraceContext } from 'effect/http';
import { TestConsole } from 'effect/testing';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Line = Schema.fromJsonString(Schema.Struct({ severity_text: Schema.String, body: Schema.String, attributes: Schema.Record(Schema.String, Schema.Unknown) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const printed = Effect.flatMap(
    TestConsole.errorLines,
    Effect.forEach((line) => Schema.decodeUnknownEffect(Line)(line)),
);

// --- [FIXTURES] ------------------------------------------------------------------------

const environment = (variables: Readonly<Record<string, string | undefined>>) =>
    Effect.sync(() => {
        Record.toEntries({
            OTEL_SDK_DISABLED: undefined,
            OTEL_LOGS_EXPORTER: 'none',
            OTEL_TRACES_EXPORTER: 'none',
            OTEL_METRICS_EXPORTER: 'none',
            OTEL_EXPORTER_OTLP_ENDPOINT: undefined,
            OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: undefined,
            OTEL_EXPORTER_OTLP_PROTOCOL: undefined,
            OTEL_EXPORTER_OTLP_METRICS_PROTOCOL: undefined,
            ...variables,
        }).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });
    });

const captureRequests = Effect.gen(function* () {
    const requests = yield* Queue.unbounded<Request>();
    const client = HttpClient.make((request) =>
        HttpClientRequest.toWeb(request).pipe(
            Effect.orDie,
            Effect.flatMap((sent) => Queue.offer(requests, sent)),
            Effect.as(HttpClientResponse.fromWeb(request, new Response())),
        ),
    );
    return { requests, client };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'continues the trace and baggage of the environment',
    Effect.fnUntraced(function* () {
        yield* environment({ TRACEPARENT: '00-0123456789abcdef0123456789abcdef-abcdef0123456789-00', BAGGAGE: 'tenant=acme%20corp;ttl=30' });
        const [parent, baggage] = yield* Effect.all([Effect.serviceOption(Tracer.ParentSpan).pipe(Effect.flatMap(Effect.fromOption)), HttpTraceContext.CurrentBaggage]).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'receiver' }, loggers: [] })));
        assert.deepStrictEqual(Struct.pick(parent, ['traceId', 'spanId', 'sampled']), { traceId: '0123456789abcdef0123456789abcdef', spanId: 'abcdef0123456789', sampled: false });
        assert.deepStrictEqual(baggage.get('tenant'), { value: 'acme corp', properties: 'ttl=30' });
    }),
);

it.effect(
    'sends a log and its span to the stated endpoint, both naming the process',
    Effect.fnUntraced(function* () {
        yield* environment({ OTEL_LOGS_EXPORTER: undefined, OTEL_TRACES_EXPORTER: undefined, OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' });
        const { requests, client } = yield* captureRequests;
        yield* Effect.logInfo('stored').pipe(Effect.withSpan('store'), Effect.provide(NodeTelemetry.layerNoDeps({ resource: { serviceName: 'ingest' }, loggers: [] })), Effect.provideService(HttpClient.HttpClient, client), Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()));
        const sent = yield* Effect.forEach(yield* Queue.clear(requests), (request) =>
            Effect.map(
                Effect.promise(() => request.bytes()),
                (body) => [new URL(request.url).pathname, new TextDecoder('latin1').decode(body)] as const,
            ),
        );
        const [logs, traces] = ['/v1/logs', '/v1/traces'].map((path) => sent.find(([pathname]) => pathname === path)?.[1] ?? '');
        assert.include(logs, 'stored');
        assert.include(traces, 'store');
        assert.isTrue([logs, traces].every((payload) => payload?.includes('service.instance.id')));
    }),
);

it.effect(
    'sends logs through given exporters in place of the environment’s',
    Effect.fnUntraced(function* () {
        yield* environment({ OTEL_LOGS_EXPORTER: undefined, OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' });
        const { requests, client } = yield* captureRequests;
        const messages = yield* Queue.unbounded<unknown>();
        const exporters = Logger.layer([Logger.make(({ message }) => Queue.offerUnsafe(messages, message))], { mergeWithExisting: true });
        yield* Effect.logInfo('stored').pipe(Effect.provide(NodeTelemetry.layerNoDeps({ resource: { serviceName: 'ingest' }, loggers: [], exporters })), Effect.provideService(HttpClient.HttpClient, client));
        assert.deepStrictEqual(yield* Queue.clear(messages), [['stored']]);
        assert.deepStrictEqual(yield* Queue.clear(requests), []);
    }),
);

it.effect(
    'collects v8js.memory.heap.used without export where a program asks for it',
    Effect.fnUntraced(function* () {
        yield* environment({});
        const snapshot = yield* Metric.snapshot.pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, loggers: [], metrics: runtimeMetrics() })), Effect.provideService(Metric.MetricRegistry, new Map()));
        assert.isTrue(snapshot.some(({ id }) => id === 'v8js.memory.heap.used'));
    }),
);

it.effect(
    'exports the scoped collector’s v8js.memory.heap.used on scope close',
    Effect.fnUntraced(function* () {
        yield* environment({ OTEL_METRICS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' });
        const { requests, client } = yield* captureRequests;
        const registry: Metric.MetricRegistry = new Map();
        yield* Effect.void.pipe(Effect.provide(NodeTelemetry.layerNoDeps({ resource: { serviceName: 'ingest' }, loggers: [] })), Effect.provideService(HttpClient.HttpClient, client), Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Effect.provideService(Metric.MetricRegistry, registry));
        const sent = yield* Queue.take(requests);
        const payload = new TextDecoder('latin1').decode(yield* Effect.promise(() => sent.bytes()));
        assert.deepStrictEqual([sent.method, sent.url, sent.headers.get('content-type')], ['POST', 'https://collector.test/v1/metrics', 'application/x-protobuf']);
        assert.isTrue(payload.includes('v8js.memory.heap.used'));
        assert.isFalse(Array.fromIterable(registry.values()).some(({ id }) => id === 'v8js.memory.heap.used'));
        assert.deepStrictEqual(yield* Queue.clear(requests), []);
    }),
);

it.effect(
    'collects no runtime metric where metrics are not exported',
    Effect.fnUntraced(function* () {
        yield* environment({ OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' });
        assert.deepStrictEqual(yield* Metric.snapshot.pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, loggers: [] })), Effect.provideService(Metric.MetricRegistry, new Map())), []);
    }),
);

it.effect.each([
    { when: 'records are exported', exporter: 'otlp', target: undefined, whileExported: false, expected: [] },
    { when: 'records stay on the machine', exporter: 'none', target: undefined, whileExported: false, expected: ['ingest.log'] },
    { when: 'the program keeps one beside its export', exporter: 'otlp', target: undefined, whileExported: true, expected: ['ingest.log'] },
    { when: 'the deployment asks for one', exporter: 'otlp', target: 'file', whileExported: false, expected: ['ingest.log'] },
    { when: 'the deployment asks for the error stream', exporter: 'none', target: 'stderr', whileExported: true, expected: [] },
])(
    'writes $expected when $when',
    Effect.fnUntraced(function* ({ exporter, target, whileExported, expected }) {
        yield* environment({});
        const { client } = yield* captureRequests;
        const fs = yield* FileSystem.FileSystem;
        const folder = yield* fs.makeTempDirectoryScoped();
        const options = NodeTelemetry.environment({ resource: { serviceName: 'ingest' }, file: { path: `${folder}/ingest.log`, whileExported }, metrics: Layer.empty });
        yield* Effect.logInfo('stored').pipe(
            Effect.provide(options.pipe(Effect.map(NodeTelemetry.layerNoDeps), Layer.unwrap)),
            Effect.provideService(HttpClient.HttpClient, client),
            Effect.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({ OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test', OTEL_LOGS_EXPORTER: exporter, ...(target !== undefined && { log: { target } }) }))),
        );
        assert.deepStrictEqual(yield* fs.readDirectory(folder), expected);
    }, Effect.provide(layer)),
);

it.effect(
    'logs an uncaught exception as fatal while its scope is open',
    Effect.fnUntraced(function* () {
        yield* environment({});
        const uncaught = (error: Error) => Effect.sync(() => process.emit('uncaughtExceptionMonitor', error, 'unhandledRejection'));
        yield* uncaught(new RangeError('lost')).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' } })));
        yield* uncaught(new RangeError('late'));
        assert.deepStrictEqual(
            (yield* printed).map(({ severity_text, body, attributes }) => [severity_text, body, attributes['exception.type'], attributes['origin']]),
            [['FATAL', 'lost', 'RangeError', 'unhandledRejection']],
        );
    }),
);

it.effect(
    'writes crash reports to the error stream while its scope is open',
    Effect.fnUntraced(function* () {
        yield* environment({});
        const settings = Effect.sync(() => [process.report.filename, process.report.reportOnUncaughtException]);
        const before = yield* settings;
        assert.deepStrictEqual(yield* settings.pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' } }))), ['stderr', true]);
        assert.deepStrictEqual(yield* settings, before);
    }),
);

it.effect.each([
    { level: undefined, configured: 'warning', expected: ['WARN'] },
    { level: 'Error', configured: 'info', expected: ['INFO', 'WARN'] },
    { level: undefined, configured: 'loud', expected: ['WARN', 'INFO', 'WARN'] },
] as const)(
    'prints $expected where a program states the level $level and its deployment $configured',
    Effect.fnUntraced(function* ({ level, configured, expected }) {
        yield* environment({});
        const configuration = ConfigProvider.layer(ConfigProvider.fromUnknown({ log: { level: configured } }));
        yield* Effect.all([Effect.logInfo('started'), Effect.logWarning('slow')]).pipe(Effect.provide(NodeTelemetry.layerConfig(NodeTelemetry.environment({ resource: { serviceName: 'ingest' }, level })).pipe(Layer.provide(configuration))));
        assert.deepStrictEqual((yield* printed).map(Struct.get('severity_text')), [...expected]);
    }),
);

it.effect(
    'reads a setting from its prefixed variable, then the given providers, then the plain variable',
    Effect.fnUntraced(function* () {
        yield* environment({ INGEST_HOST: 'prefixed', HOST: 'plain', PORT: '1', REGION: 'plain' });
        const preferences = ConfigProvider.fromUnknown({ host: 'given', port: '2' });
        const settings = yield* Config.all({ host: Config.String('host'), port: Config.String('port'), region: Config.String('region') }).pipe(Effect.provide(ConfigProvider.layer(NodeTelemetry.configProvider('ingest', preferences))));
        assert.deepStrictEqual(settings, { host: 'prefixed', port: '2', region: 'plain' });
    }),
);

it.effect.each([
    { end: 'an interruption', exit: Exit.interrupt(1), code: 0 },
    { end: 'a defect', exit: Exit.die(new Error('failed')), code: 1 },
])(
    'exits with $code after $end',
    Effect.fnUntraced(function* ({ exit, code }) {
        const exited = yield* Effect.callback<number>((resume) => {
            NodeTelemetry.teardown(exit, (status) => {
                resume(Effect.succeed(status));
            });
        });
        assert.strictEqual(exited, code);
    }),
);
