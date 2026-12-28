import process from 'node:process';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { LogFile } from '@rasm/telemetry/logs/file';
import { runtimeMetrics } from '@rasm/telemetry/metrics/runtime.node';
import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
import { Array, Cause, ConfigProvider, Effect, Fiber, FileSystem, Function, Latch, Layer, Logger, Metric, Queue, Record, References, Schema, Stream, Struct, Tracer, TxDeferred } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { ChildProcess } from 'effect/process';
import { collector } from '#/collector';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ingest = { resource: { serviceName: 'ingest' } } as const;

const withEnvironment = (env: Readonly<Record<string, string>>) => Layer.provide([layerNodeHttp, ConfigProvider.layer(ConfigProvider.fromEnv({ env }))]);

const withOwnMetrics = Effect.provideServiceEffect(
    Metric.MetricRegistry,
    Effect.sync(() => new Map()),
);

const bodies = (path: string) =>
    FileSystem.FileSystem.use((fs) => fs.readFileString(path)).pipe(
        Effect.flatMap((text) => Effect.forEach(text.trim().split('\n'), (line) => Schema.decodeEffect(Schema.fromJsonString(LogFile.Line))(line))),
        Effect.map(Array.map(({ severity_text, body }) => [severity_text, body])),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'continues the trace and baggage of the environment',
    Effect.fnUntraced(function* () {
        const environment = { TRACEPARENT: '00-0123456789abcdef0123456789abcdef-abcdef0123456789-00', BAGGAGE: 'tenant=acme%20corp;ttl=30' };
        const [parent, baggage] = yield* Effect.all([Effect.serviceOption(Tracer.ParentSpan).pipe(Effect.flatMap(Effect.fromOption)), HttpTraceContext.CurrentBaggage]).pipe(Effect.provide(NodeTelemetry.layerNoDeps({ ...ingest, loggers: [] }).pipe(withEnvironment(environment))));
        assert.deepStrictEqual(Struct.pick(parent, ['traceId', 'spanId', 'sampled']), { traceId: '0123456789abcdef0123456789abcdef', spanId: 'abcdef0123456789', sampled: false });
        assert.deepStrictEqual(baggage.get('tenant'), { value: 'acme corp', properties: 'ttl=30' });
    }),
);

it.effect(
    'sends a log, its span and the figures of its process, all naming one instance',
    Effect.fnUntraced(function* () {
        const { address, received } = yield* collector;
        yield* Effect.logInfo('stored').pipe(Effect.withSpan('store'), Effect.provide(NodeTelemetry.layerNoDeps({ ...ingest, loggers: [] }).pipe(withEnvironment({ OTEL_EXPORTER_OTLP_ENDPOINT: address, OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json' }))));
        const { logs, spans, metrics, resources } = yield* received;
        assert.deepStrictEqual({ logs: logs.map(({ body }) => body.stringValue), spans: spans.map(Struct.get('name')), figures: Array.dedupe(metrics.map(Struct.get('name'))).toSorted() }, { logs: ['stored'], spans: ['store'], figures: ['process.cpu.time', 'process.memory.usage'] });
        const instances = resources.map((attributes) => attributes.get('service.instance.id')?.['stringValue']);
        assert.lengthOf(instances, 3);
        assert.deepStrictEqual(Array.dedupe(instances), [instances[0]]);
        assert.isDefined(instances[0]);
    }, withOwnMetrics),
);

it.effect(
    'sends logs through given exporters in place of the environment’s',
    Effect.fnUntraced(function* () {
        const { address, requests } = yield* collector;
        const messages = yield* Queue.unbounded<unknown>();
        const exporters = Logger.layer([Logger.make(({ message }) => Queue.offerUnsafe(messages, message))], { mergeWithExisting: true });
        yield* Effect.logInfo('stored').pipe(Effect.provide(NodeTelemetry.layerNoDeps({ ...ingest, loggers: [], exporters }).pipe(withEnvironment({ OTEL_EXPORTER_OTLP_ENDPOINT: address }))));
        assert.deepStrictEqual(yield* Queue.clear(messages), [['stored']]);
        assert.deepStrictEqual(yield* Queue.clear(requests), []);
    }),
);

it.effect.each([
    { program: 'states none', metrics: undefined, expected: [] },
    {
        program: 'asks for the event loop',
        metrics: runtimeMetrics({ process: false, eventLoop: {} }),
        expected: ['nodejs.eventloop.delay.max', 'nodejs.eventloop.delay.mean', 'nodejs.eventloop.delay.min', 'nodejs.eventloop.delay.p50', 'nodejs.eventloop.delay.p90', 'nodejs.eventloop.delay.p99', 'nodejs.eventloop.delay.stddev', 'nodejs.eventloop.time', 'nodejs.eventloop.utilization'],
    },
])(
    'collects $expected without an export where a program $program',
    Effect.fnUntraced(function* ({ metrics, expected }) {
        const snapshot = yield* Metric.snapshot.pipe(Effect.provide(NodeTelemetry.layerNoDeps({ ...ingest, loggers: [], metrics }).pipe(withEnvironment({}))));
        assert.deepStrictEqual(Array.dedupe(snapshot.map(Struct.get('id'))).toSorted(), expected);
    }, withOwnMetrics),
);

it.effect.each([
    { when: 'records are exported', exporter: ' OTLP ', target: undefined, whileExported: false, expected: [] },
    { when: 'records stay on the machine', exporter: 'none', target: undefined, whileExported: false, expected: ['ingest.log'] },
    { when: 'the program keeps one beside its export', exporter: 'otlp', target: undefined, whileExported: true, expected: ['ingest.log'] },
    { when: 'the deployment asks for one', exporter: 'otlp', target: 'file', whileExported: false, expected: ['ingest.log'] },
    { when: 'the deployment asks for the error stream', exporter: 'none', target: 'stderr', whileExported: true, expected: [] },
])(
    'writes $expected when $when',
    Effect.fnUntraced(function* ({ exporter, target, whileExported, expected }) {
        const { address } = yield* collector;
        const fs = yield* FileSystem.FileSystem;
        const folder = yield* fs.makeTempDirectoryScoped();
        const options = NodeTelemetry.environment({ ...ingest, file: { path: `${folder}/ingest.log`, whileExported }, metrics: Layer.empty });
        const settings = ConfigProvider.layer(ConfigProvider.fromUnknown({ OTEL_EXPORTER_OTLP_ENDPOINT: address, OTEL_LOGS_EXPORTER: exporter, ...(target !== undefined && { log: { target } }) }));
        yield* Effect.logInfo('stored').pipe(Effect.provide(NodeTelemetry.layerConfig(options).pipe(Layer.provide(settings))));
        assert.deepStrictEqual(yield* fs.readDirectory(folder), expected);
    }, Effect.provide(layer)),
);

it.live.each([
    {
        ending: 'throw',
        status: 1,
        expectedLines: [
            ['INFO', 'started'],
            ['FATAL', 'lost'],
        ],
        reports: ['ingest.report.json'],
    },
    {
        ending: 'reject',
        status: 1,
        expectedLines: [
            ['INFO', 'started'],
            ['FATAL', 'lost'],
        ],
        reports: ['ingest.report.json'],
    },
    { ending: 'exit', status: 3, expectedLines: [['INFO', 'started']], reports: [] },
])(
    'keeps the last records of a process that ends by $ending, its crash reaching the collector',
    Effect.fnUntraced(function* ({ ending, status, expectedLines, reports }) {
        const { address, received } = yield* collector;
        const fs = yield* FileSystem.FileSystem;
        const folder = yield* fs.makeTempDirectoryScoped();
        const env = { OTEL_EXPORTER_OTLP_ENDPOINT: address, OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json', OTEL_BLRP_SCHEDULE_DELAY: '3600000', OTEL_METRICS_EXPORTER: 'none' };
        const program = `
            import { runMain } from '@effect/platform-node/NodeRuntime';
            import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
            import { Effect } from 'effect';
            const [, path, ending] = process.argv;
            const endings = { throw: () => { throw new RangeError('lost'); }, reject: () => Promise.reject(new RangeError('lost')), exit: () => process.exit(3) };
            Effect.logInfo('started').pipe(
                Effect.andThen(Effect.sync(() => setImmediate(endings[ending]))),
                Effect.andThen(Effect.never),
                Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, file: { path, whileExported: true, batchWindow: '1 hour' } })),
                runMain,
            );
        `;
        const child = yield* ChildProcess.make(process.execPath, ['--input-type=module', '--eval', program, `${folder}/ingest.log`, ending], { cwd: import.meta.dirname, env, extendEnv: true });
        const [errorOutput, exitCode] = yield* Effect.all([child.stderr.pipe(Stream.decodeText(), Stream.mkString), child.exitCode], { concurrency: 'unbounded' });
        assert.deepStrictEqual([exitCode, yield* bodies(`${folder}/ingest.log`)], [status, expectedLines]);
        assert.sameMembers(yield* fs.readDirectory(folder), ['ingest.log', ...reports]);
        assert.deepStrictEqual(
            (yield* received).logs.map(({ severityText, body, attributes }) => [severityText.toUpperCase(), body.stringValue ?? attributes.find(({ key }) => key === 'exception.message')?.value['stringValue']]),
            reports.flatMap(() => expectedLines),
        );
        assert.strictEqual(errorOutput.includes('RangeError: lost'), status === 1);
    }, Effect.provide(layer)),
);

it.live(
    'reports each stalled fiber and its span without consuming a callback’s iterator',
    Effect.fnUntraced(function* () {
        const logEntries = yield* Queue.unbounded<{ readonly message: unknown; readonly span: string | undefined; readonly waits: unknown; readonly id: unknown }>();
        const logger = Logger.make(({ message, fiber }) => {
            const parent = fiber.cache.span;
            const annotations = fiber.getRef(References.CurrentLogAnnotations);
            return Queue.offerUnsafe(logEntries, { message, span: parent?._tag === 'Span' ? parent.name : undefined, waits: annotations['fiber.waits_on'], id: annotations['fiber.id'] });
        });
        yield* Effect.gen(function* () {
            const latch = yield* Latch.make();
            const transaction = yield* TxDeferred.make<number>();
            const importing = yield* Effect.forkScoped(Effect.withSpan(latch.await, 'import'));
            const committing = yield* Effect.forkScoped(Effect.withSpan(TxDeferred.await(transaction), 'commit'));
            const workers = [importing, committing];
            const iterator = workers.values();
            const mixed = [importing, latch, iterator, transaction.ref, Effect.never, committing];
            const waits = `fiber #${importing.id}, Latch, TxRef, Effect.never, fiber #${committing.id}`;
            const joining = yield* Effect.forkScoped(Effect.withSpan(Fiber.joinAll(workers), 'join'));
            const callbacks = yield* Effect.all(Record.map({ array: mixed, set: new Set(mixed), iterator }, (blockedOn: object, span) => Effect.forkScoped(Effect.withSpan(Effect.callback(Function.constVoid, { blockedOn }), span))));
            const expected = [
                { id: importing.id, span: 'import', waits: 'Latch' },
                { id: committing.id, span: 'commit', waits: 'TxRef' },
                { id: joining.id, span: 'join', waits: `fiber #${importing.id}, fiber #${committing.id}` },
                { id: callbacks.array.id, span: 'array', waits },
                { id: callbacks.set.id, span: 'set', waits },
                { id: callbacks.iterator.id, span: 'iterator', waits: 'blocked' },
            ];
            const stalled = yield* Queue.takeN(logEntries, expected.length);
            yield* latch.open;
            yield* TxDeferred.succeed(transaction, 42);
            assert.sameDeepMembers(
                stalled,
                expected.map((entry) => ({ ...entry, message: ['fiber stands still'] })),
            );
            assert.deepStrictEqual(yield* Fiber.joinAll(iterator), [undefined, 42]);
        }).pipe(Effect.scoped, Effect.provide(NodeTelemetry.layer({ ...ingest, loggers: [logger], quietFor: '20 millis', exporters: Layer.empty, metrics: Layer.empty })));
    }),
);

it.live(
    'reports a detached fiber that dies as the telemetry scope closes',
    Effect.fnUntraced(function* () {
        const entries = yield* Queue.unbounded<{ readonly id: unknown; readonly message: unknown; readonly defect: unknown }>();
        const logger = Logger.make(({ fiber, message, cause }) => Queue.offerUnsafe(entries, { id: fiber.getRef(References.CurrentLogAnnotations)['fiber.id'], message, defect: Cause.squash(cause) }));
        const task = Effect.yieldNow.pipe(Effect.andThen(Effect.die('unseen')), Effect.forkDetach);
        const { id } = yield* task.pipe(Effect.provide(NodeTelemetry.layer({ ...ingest, loggers: [logger], quietFor: '1 minute', exporters: Layer.empty, metrics: Layer.empty })));
        assert.deepStrictEqual(yield* Queue.clear(entries), [{ id, message: ['defect of a fiber nobody joined'], defect: 'unseen' }]);
    }),
);
