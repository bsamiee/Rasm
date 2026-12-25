import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { assert, it } from '@effect/vitest';
import { Telemetry } from '@rasm/telemetry/telemetry';
import { Array, ConfigProvider, Effect, Layer, Logger, type LogLevel, Metric, Order, Queue, Struct } from 'effect';
import { OtlpExporter } from 'effect/observability';
import { collector } from '#/collector';

// --- [OPERATIONS] ----------------------------------------------------------------------

const withEnvironment = (env: Readonly<Record<string, string>>) => Layer.provide([layerNodeHttp, ConfigProvider.layer(ConfigProvider.fromEnv({ env }))]);

const sender = { loggers: [], resource: { serviceName: 'sender' } } as const;

const work = Effect.logWarning('disk full').pipe(Effect.andThen(Metric.update(Metric.counter('jobs.completed'), 1)), Effect.withSpan('job'));

const flush = OtlpExporter.Flusher.use((flusher) => flusher.flush);

const withOwnMetrics = Effect.provideServiceEffect(
    Metric.MetricRegistry,
    Effect.sync(() => new Map()),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { when: 'an endpoint alone is stated', env: {}, signals: ['logs', 'metrics', 'traces'], type: 'application/x-protobuf' },
    { when: 'the protocol is http/json', env: { OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json' }, signals: ['logs', 'metrics', 'traces'], type: 'application/json' },
    { when: 'the protocol is gRPC, which no request here speaks', env: { OTEL_EXPORTER_OTLP_PROTOCOL: 'grpc' }, signals: ['logs', 'metrics', 'traces'], type: 'application/x-protobuf' },
    { when: 'one signal is turned off', env: { OTEL_METRICS_EXPORTER: 'none' }, signals: ['logs', 'traces'], type: 'application/x-protobuf' },
])(
    'sends 100 records of $signals in one request each as $type when $when',
    Effect.fnUntraced(function* ({ env, signals, type }) {
        const { address, requests } = yield* collector;
        yield* Effect.replicateEffect(work, 100).pipe(Effect.provide(Telemetry.layer(sender).pipe(withEnvironment({ OTEL_EXPORTER_OTLP_ENDPOINT: address, ...env }))));
        const sentRequests = (yield* Queue.clear(requests)).map(({ path, headers }) => ({ path, type: headers['content-type'] }));
        assert.deepStrictEqual(
            Array.sortWith(sentRequests, Struct.get('path'), Order.String),
            signals.map((signal) => ({ path: `/v1/${signal}`, type })),
        );
    }, withOwnMetrics),
);

it.effect.each([
    { deployment: 'nothing', env: {}, encoding: 'gzip', tenant: 'north, west', spans: [] },
    { deployment: 'its own', env: { OTEL_EXPORTER_OTLP_COMPRESSION: 'none', OTEL_TRACES_SAMPLER: 'always_on', OTEL_EXPORTER_OTLP_HEADERS: 'x-tenant=south' }, encoding: undefined, tenant: 'south', spans: ['/v1/traces'] },
] as const)(
    'exports as the program states where its deployment states $deployment',
    Effect.fnUntraced(function* ({ env, encoding, tenant, spans }) {
        const { address, requests } = yield* collector;
        yield* Effect.replicateEffect(work, 100).pipe(Effect.provide(Telemetry.layer({ ...sender, baseUrl: address, headers: { 'X-Tenant': 'north, west' }, compression: 'gzip', tracerSampler: { ratio: 0 } }).pipe(withEnvironment(env))));
        const sentRequests = yield* Queue.clear(requests);
        assert.sameMembers(sentRequests.map(Struct.get('path')), ['/v1/logs', '/v1/metrics', ...spans]);
        assert.strictEqual(sentRequests.find(({ path }) => path === '/v1/logs')?.headers['content-encoding'], encoding);
        assert.deepStrictEqual(Array.dedupe(sentRequests.map(({ headers }) => headers['x-tenant'])), [tenant]);
    }, withOwnMetrics),
);

it.effect(
    'sends counts that add up over the instances of one service',
    Effect.fnUntraced(function* () {
        const { address, received } = yield* collector;
        const instance = Effect.forEach([2, 3], (jobs) => Effect.andThen(Metric.update(Metric.counter('jobs.completed'), jobs), flush)).pipe(
            Effect.provide(Telemetry.layer(sender).pipe(withEnvironment({ OTEL_EXPORTER_OTLP_ENDPOINT: address, OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json' })), { local: true }),
            withOwnMetrics,
        );
        yield* Effect.all([instance, instance], { concurrency: 'unbounded' });
        const { metrics } = yield* received;
        const dataPoints = metrics.filter(({ name }) => name === 'jobs.completed').flatMap(({ sum }) => sum?.dataPoints ?? []);
        assert.strictEqual(Math.sumPrecise(dataPoints.map(Struct.get('asDouble'))), 2 * (2 + 3));
    }),
);

it.effect(
    'counts the logs and spans a full queue refuses, and tells the program of each',
    Effect.fnUntraced(function* () {
        const { address } = yield* collector;
        const dropCounts = yield* Queue.unbounded<number>();
        const onDrop = (count: number) => {
            Queue.offerUnsafe(dropCounts, count);
        };
        yield* Effect.all([Effect.replicateEffect(Effect.logWarning('disk full'), 5), Effect.replicateEffect(Effect.withSpan(Effect.void, 'job'), 7)]).pipe(
            Effect.provide(Telemetry.layer({ ...sender, onDrop }).pipe(withEnvironment({ OTEL_EXPORTER_OTLP_ENDPOINT: address, OTEL_BLRP_MAX_QUEUE_SIZE: '2', OTEL_BSP_MAX_QUEUE_SIZE: '3' }))),
        );
        assert.deepStrictEqual(
            (yield* Metric.snapshot).filter(({ attributes }) => attributes?.['error.type'] === 'queue_full').map(({ id, state }) => [id, state]),
            [
                ['otel.sdk.processor.log.processed', { count: 5 - 2, incremental: true }],
                ['otel.sdk.processor.span.processed', { count: 7 - 3, incremental: true }],
            ],
        );
        assert.strictEqual(Math.sumPrecise(yield* Queue.clear(dropCounts)), 5 - 2 + 7 - 3);
    }, withOwnMetrics),
);

it.effect.each([
    { level: undefined, configured: 'warning', expected: ['Warn'] },
    { level: 'Error', configured: 'info', expected: ['Info', 'Warn'] },
    { level: undefined, configured: 'loud', expected: ['Warn', 'Info', 'Warn'] },
] as const)(
    'logs $expected where a program states the level $level and its deployment $configured',
    Effect.fnUntraced(function* ({ level, configured, expected }) {
        const levels = yield* Queue.unbounded<LogLevel.LogLevel>();
        const options = Telemetry.environment({ ...sender, level, loggers: [Logger.make(({ logLevel }) => Queue.offerUnsafe(levels, logLevel))] });
        yield* Effect.all([Effect.logInfo('started'), Effect.logWarning('slow')]).pipe(Effect.provide(Telemetry.layerConfig(options).pipe(Layer.provide([layerNodeHttp, ConfigProvider.layer(ConfigProvider.fromUnknown({ log: { level: configured } }))]))));
        assert.deepStrictEqual(yield* Queue.clear(levels), [...expected]);
    }),
);
