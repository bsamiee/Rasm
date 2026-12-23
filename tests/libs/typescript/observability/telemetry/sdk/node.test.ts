import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { diag, logs, metrics } from '@opentelemetry/api';
import type { LogRecordProcessor } from '@opentelemetry/sdk-logs';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Array, Config, ConfigProvider, Effect, Exit, FileSystem, Function, Layer, Logger, Metric, Queue, Record, Schema, Struct, Tracer } from 'effect';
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
            OTEL_CONFIG_FILE: undefined,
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

const processor = (onEmit: LogRecordProcessor['onEmit']): LogRecordProcessor => ({ onEmit, forceFlush: () => Promise.resolve(), shutdown: () => Promise.resolve() });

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
        const [parent, baggage] = yield* Effect.all([Effect.serviceOption(Tracer.ParentSpan).pipe(Effect.flatMap(Effect.fromOption)), HttpTraceContext.CurrentBaggage]).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'receiver' }, sinks: [] })));
        assert.deepStrictEqual(Struct.pick(parent, ['traceId', 'spanId', 'sampled']), { traceId: '0123456789abcdef0123456789abcdef', spanId: 'abcdef0123456789', sampled: false });
        assert.deepStrictEqual(baggage.get('tenant'), { value: 'acme corp', properties: 'ttl=30' });
    }),
);

it.effect(
    'sends logs to the log processors of the SDK',
    Effect.fnUntraced(function* () {
        yield* environment({});
        const bodies = yield* Queue.unbounded<unknown>();
        yield* Effect.logInfo('stored').pipe(
            Effect.provide(
                NodeTelemetry.layer({
                    resource: { serviceName: 'ingest' },
                    sinks: [],
                    metrics: false,
                    sdk: {
                        spanProcessors: [],
                        logRecordProcessors: [
                            processor(({ body }) => {
                                Queue.offerUnsafe(bodies, body);
                            }),
                        ],
                    },
                }),
            ),
        );
        assert.deepStrictEqual(yield* Queue.clear(bodies), ['stored']);
    }),
);

it.effect(
    'logs a repeated SDK diagnostic once per level until 256 others followed it',
    Effect.fnUntraced(function* () {
        yield* environment({});
        const diagnostics = yield* Queue.unbounded<readonly [level: string, message: unknown]>();
        yield* Effect.sync(() => {
            diag.warn('export failed');
            diag.warn('export failed');
            diag.error('export failed');
            Array.makeBy(256, (index) => diag.warn(`export ${index} failed`));
            diag.warn('export failed');
        }).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sinks: [Logger.make(({ logLevel, message }) => Queue.offerUnsafe(diagnostics, [logLevel, message]))], metrics: false, sdk: { logLevel: 'WARN', spanProcessors: [], logRecordProcessors: [processor(Function.constVoid)] } })));
        const repeated = (yield* Queue.clear(diagnostics)).filter(([, message]) => Array.ensure(message)[0] === 'export failed');
        assert.deepStrictEqual(
            repeated.map(([level]) => level),
            ['Warn', 'Error', 'Warn'],
        );
    }),
);

it.effect(
    'starts no SDK when the configuration file disables it and keeps printing logs',
    Effect.fnUntraced(function* () {
        const fs = yield* FileSystem.FileSystem;
        const file = yield* fs.makeTempFileScoped({ suffix: '.yaml' });
        yield* fs.writeFileString(file, 'file_format: "1.0"\ndisabled: true\n');
        yield* environment({ OTEL_CONFIG_FILE: file });
        const before = logs.getLoggerProvider();
        const during = yield* Effect.logInfo('printed').pipe(Effect.andThen(Effect.sync(() => logs.getLoggerProvider())), Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sdk: { logRecordProcessors: [processor(Function.constVoid)] } })));
        assert.strictEqual(during, before);
        assert.deepStrictEqual((yield* printed).map(Struct.get('body')), ['printed']);
    }, Effect.provide(layer)),
);

it.effect(
    'populates v8js.memory.heap.used without registering an OpenTelemetry meter provider when export is disabled',
    Effect.fnUntraced(function* () {
        yield* environment({});
        const before = metrics.getMeterProvider();
        const [snapshot, during] = yield* Effect.all([Metric.snapshot, Effect.sync(() => metrics.getMeterProvider())]).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sinks: [], metrics: { export: false } })), Effect.provideService(Metric.MetricRegistry, new Map()));
        assert.isTrue(snapshot.some(({ id }) => id === 'v8js.memory.heap.used'));
        assert.strictEqual(during, before);
    }),
);

it.effect(
    'clears meter_provider from OTEL_CONFIG_FILE without registering an OpenTelemetry meter provider',
    Effect.fnUntraced(function* () {
        const fs = yield* FileSystem.FileSystem;
        const file = yield* fs.makeTempFileScoped({ suffix: '.yaml' });
        yield* fs.writeFileString(file, 'file_format: "1.0"\nmeter_provider:\n  readers:\n    - periodic:\n        exporter:\n          console: {}\n');
        yield* environment({ OTEL_CONFIG_FILE: file });
        const before = metrics.getMeterProvider();
        const during = yield* Effect.sync(() => metrics.getMeterProvider()).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sinks: [], metrics: false })));
        assert.strictEqual(during, before);
    }, Effect.provide(layer)),
);

it.effect(
    'exports the scoped collector’s v8js.memory.heap.used on scope close',
    Effect.fnUntraced(function* () {
        yield* environment({ OTEL_METRICS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' });
        const { requests, client } = yield* captureRequests;
        const registry: Metric.MetricRegistry = new Map();
        yield* Effect.void.pipe(
            Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sinks: [], metrics: {} })),
            Effect.provideService(HttpClient.HttpClient, client),
            Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()),
            Effect.provideService(Metric.MetricRegistry, registry),
        );
        const sent = yield* Queue.take(requests);
        const payload = new TextDecoder('latin1').decode(yield* Effect.promise(() => sent.bytes()));
        assert.deepStrictEqual([sent.method, sent.url, sent.headers.get('content-type')], ['POST', 'https://collector.test/v1/metrics', 'application/x-protobuf']);
        assert.isTrue(payload.includes('v8js.memory.heap.used'));
        assert.isFalse(Array.fromIterable(registry.values()).some(({ id }) => id === 'v8js.memory.heap.used'));
        assert.deepStrictEqual(yield* Queue.clear(requests), []);
    }),
);

it.effect(
    'exports OTLP protobuf when OTEL_EXPORTER_OTLP_METRICS_ENDPOINT is set and skips collectors when OTEL_METRICS_EXPORTER is none',
    Effect.fnUntraced(function* () {
        const { requests, client } = yield* captureRequests;
        yield* environment({ OTEL_METRICS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' });
        yield* Metric.update(Metric.counter('jobs.completed'), 1).pipe(
            Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sinks: [] })),
            Effect.provideService(HttpClient.HttpClient, client),
            Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()),
            Effect.provideService(Metric.MetricRegistry, new Map()),
        );
        const sent = yield* Queue.take(requests);
        assert.deepStrictEqual([sent.method, sent.url, sent.headers.get('content-type')], ['POST', 'https://collector.test/v1/metrics', 'application/x-protobuf']);
        yield* Queue.clear(requests);
        yield* environment({ OTEL_METRICS_EXPORTER: 'none', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' });
        const inactiveSnapshot = yield* Metric.snapshot.pipe(
            Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sinks: [] })),
            Effect.provideService(HttpClient.HttpClient, client),
            Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()),
            Effect.provideService(Metric.MetricRegistry, new Map()),
        );
        assert.deepStrictEqual(inactiveSnapshot, []);
        assert.deepStrictEqual(yield* Queue.clear(requests), []);
    }),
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
    { level: 'Info', configured: 'warning', expected: ['INFO', 'WARN'] },
    { level: undefined, configured: 'loud', expected: ['WARN', 'INFO', 'WARN'] },
] as const)(
    'prints $expected with the level $level and the configured level $configured',
    Effect.fnUntraced(function* ({ level, configured, expected }) {
        yield* environment({});
        yield* Effect.all([Effect.logInfo('started'), Effect.logWarning('slow')]).pipe(Effect.provide(NodeTelemetry.layerFromConfig({ resource: { serviceName: 'ingest' }, target: 'stderr', level }).pipe(Layer.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({ log: { level: configured } }))))));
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
