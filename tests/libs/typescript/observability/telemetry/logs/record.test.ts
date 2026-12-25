import { assert, it } from '@effect/vitest';
import { LogFile } from '@rasm/telemetry/logs/file';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { SystemStatistics } from '@rasm/telemetry/metrics/system-statistics.node';
import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
import { Cause, ConfigProvider, Context, Effect, ErrorReporter, Layer, PlatformError, Predicate, Queue, Redactable, References, Schema, Struct, Tracer } from 'effect';
import { TestClock, TestConsole } from 'effect/testing';
import { collector } from '#/collector';

// --- [TYPES] ---------------------------------------------------------------------------

const Line = Schema.fromJsonString(Schema.toEncoded(LogFile.Line));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLine = Schema.decodeUnknownEffect(Line);

// --- [FIXTURES] ------------------------------------------------------------------------

const TRACE = '0123456789abcdef0123456789abcdef';
const SPAN = 'abcdef0123456789';

const baseOptions = { resource: { serviceName: 'ingest' }, metrics: Layer.empty, exporters: Layer.empty };

const readLines = Effect.flatMap(
    TestConsole.errorLines,
    Effect.forEach((line) => decodeLine(line)),
);

const readRecords = <A, E, R>(effect: Effect.Effect<A, E, R>, options?: Partial<Pick<Parameters<typeof NodeTelemetry.layer>[0], 'resource' | 'level' | 'filter'>>) => effect.pipe(Effect.provide(NodeTelemetry.layer({ ...baseOptions, level: 'Trace', ...options })), Effect.andThen(readLines));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'prints the time, annotations and resource of a log, hiding redacted values',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(Date.UTC(2026, 0, 2, 3, 4, 5, 678));
        const secret: Redactable.Redactable = { [Redactable.symbolRedactable]: () => '[hidden]' };
        const records = yield* readRecords(Effect.logWarning('blocked', secret).pipe(Effect.annotateLogs({ attempt: 3 })), { resource: { serviceName: 'ingest', serviceVersion: '2.3', attributes: { region: 'west' } } });
        assert.lengthOf(records, 1);
        assert.containSubset(records, [{ timestamp: '2026-01-02T03:04:05.678000Z', body: 'blocked [hidden]', scope: 'ingest', attributes: { attempt: 3 }, resource: { 'service.name': 'ingest', 'service.version': '2.3', region: 'west' } }]);
    }),
);

it.effect(
    'numbers each level as the exporter sends it',
    Effect.fnUntraced(function* () {
        const { address, received } = yield* collector;
        const environment = ConfigProvider.fromEnv({ env: { OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json' } });
        const { exporters: _, ...exported } = baseOptions;
        yield* Effect.forEach(['Trace', 'Debug', 'Info', 'Warn', 'Error', 'Fatal'] as const, (level) => Effect.logWithLevel(level)(level)).pipe(Effect.provide(NodeTelemetry.layer({ ...exported, level: 'Trace', baseUrl: address }).pipe(Layer.provide(ConfigProvider.layer(environment)))));
        const lines = yield* readLines;
        const { logs } = yield* received;
        assert.lengthOf(lines, 6);
        assert.deepStrictEqual(
            lines.map((line) => [line.body, line.severity_number]),
            logs.map((record) => [record.body.stringValue, record.severityNumber]),
        );
    }),
);

it.effect.each([
    { parent: 'a sampled parent', span: { traceId: TRACE, spanId: SPAN, sampled: true }, expected: { trace_id: TRACE, span_id: SPAN, trace_flags: '01' } },
    { parent: 'an unsampled parent', span: { traceId: TRACE, spanId: SPAN, sampled: false }, expected: { trace_id: TRACE, span_id: SPAN, trace_flags: '00' } },
    { parent: 'a parent with a 64-bit trace identifier', span: { traceId: '0123456789abcdef', spanId: SPAN, sampled: true }, expected: { trace_id: '00000000000000000123456789abcdef', span_id: SPAN, trace_flags: '01' } },
    { parent: 'a parent whose trace identifier is zero', span: { traceId: '0'.repeat(32), spanId: SPAN }, expected: {} },
    { parent: 'a parent whose span identifier is zero', span: { traceId: TRACE, spanId: '0'.repeat(16) }, expected: {} },
    { parent: 'a parent that disables propagation', span: { traceId: TRACE, spanId: SPAN, annotations: Context.make(Tracer.DisablePropagation, true) }, expected: {} },
])(
    'prints the trace context of $parent',
    Effect.fnUntraced(function* ({ span, expected }) {
        const records = yield* readRecords(Effect.logInfo('remote').pipe(Effect.withParentSpan(Tracer.externalSpan(span))));
        assert.deepStrictEqual(records.map(Struct.pick(['trace_id', 'span_id', 'trace_flags'])), [expected]);
    }),
);

it.effect(
    'takes the trace context of the nearest propagating ancestor and keeps the span as the scope',
    Effect.fnUntraced(function* () {
        const records = yield* readRecords(Effect.logInfo('work').pipe(Effect.withSpan('worker.child', { annotations: Context.make(Tracer.DisablePropagation, true) }), Effect.withParentSpan(Tracer.externalSpan({ traceId: TRACE, spanId: SPAN, sampled: false }))));
        assert.deepStrictEqual(records.map(Struct.pick(['scope', 'trace_id', 'span_id', 'trace_flags'])), [{ scope: 'worker.child', trace_id: TRACE, span_id: SPAN, trace_flags: '00' }]);
    }),
);

it.effect(
    'names the calling code of a log from warning severity on',
    Effect.fnUntraced(function* () {
        const stack = 'Error\n    at dispatch (/srv/ingest.ts:8:3)';
        const records = yield* readRecords(Effect.all([Effect.logInfo('quiet'), Effect.logWarning('loud')]).pipe(Effect.provideService(References.CurrentStackFrame, { name: 'dispatch', stack: () => stack, parent: undefined })));
        assert.deepStrictEqual(
            records.map(({ body, attributes }) => [body, attributes?.['code.function.name'], attributes?.['code.stacktrace']]),
            [
                ['quiet', undefined, undefined],
                ['loud', 'dispatch', stack],
            ],
        );
    }),
);

it.effect(
    'prints a reported error with its type, message and stack trace',
    Effect.fnUntraced(function* () {
        const records = yield* readRecords(Cause.die(new TypeError('malformed message')).pipe(ErrorReporter.report));
        assert.deepStrictEqual(
            records.map(({ body, attributes }) => [body, attributes?.['exception.type'], attributes?.['exception.message']]),
            [['malformed message', 'TypeError', 'malformed message']],
        );
        assert.deepStrictEqual(
            records
                .map(({ attributes }) => attributes?.['exception.stacktrace'])
                .filter(Predicate.isString)
                .map((stack) => stack.split('\n    at ', 1)),
            [['TypeError: malformed message']],
        );
    }),
);

it.effect.each([
    {
        rule: 'the longest filter that ends its scope at a dot',
        filter: { worker: 'Debug', 'worker.io': 'Warn' },
        logs: Effect.all([
            Effect.logDebug('parent').pipe(Effect.annotateLogs({ scope: 'worker' })),
            Effect.logInfo('child below').pipe(Effect.annotateLogs({ scope: 'worker.io.read' })),
            Effect.logWarning('child at').pipe(Effect.annotateLogs({ scope: 'worker.io.read' })),
            Effect.logDebug('same prefix').pipe(Effect.annotateLogs({ scope: 'workerish' })),
            Effect.logError('no scope'),
        ]),
        expected: ['parent', 'child at', 'no scope'],
    },
    { rule: 'the nearest enclosing span that has a filter', filter: { 'worker.io': 'Debug' }, logs: Effect.logDebug('read').pipe(Effect.withSpan('unfiltered'), Effect.withSpan('worker.io')), expected: ['read'] },
    { rule: 'a scope annotation before the span', filter: { 'worker.io': 'Info', database: 'Warn' }, logs: Effect.all([Effect.logInfo('annotated').pipe(Effect.annotateLogs({ scope: 'worker.io' })), Effect.logInfo('span')]).pipe(Effect.withSpan('database')), expected: ['annotated'] },
] as const)(
    'sets the level of a log by $rule',
    Effect.fnUntraced(function* ({ filter, logs, expected }) {
        const records = yield* readRecords(Effect.asVoid(logs), { level: 'Error', filter });
        assert.deepStrictEqual(records.map(Struct.get('body')), [...expected]);
    }),
);

it.effect(
    'writes a log to the system log as text with sorted fields, quoting ambiguous values',
    Effect.fnUntraced(function* () {
        const lines = yield* Queue.unbounded<readonly [category: string, severity: string, message: string]>();
        const fiberId = yield* Effect.fiberId;
        yield* Effect.logInfo('done').pipe(
            Effect.annotateLogs({ z: 'two words', 'bad key': 'a=b', empty: '', omitted: undefined, quote: 'a"b', alpha: 42, '': 'blank' }),
            Effect.provide(NodeTelemetry.layerSystem({ ...baseOptions, loggers: [] }).pipe(Layer.provide([Layer.succeed(SystemLog, { open: () => Effect.succeed((category, severity, message) => Queue.offerUnsafe(lines, [category, severity, message()])) }), SystemStatistics.layer]))),
        );
        assert.deepStrictEqual(yield* Queue.clear(lines), [['ingest', 'Info', `done _=blank alpha=42 bad_key="a=b" effect.fiberId=${fiberId} empty="" quote="a\\"b" z="two words"`]]);
    }),
);

it.effect(
    'tells the system log of a setting its deployment states wrong',
    Effect.fnUntraced(function* () {
        const lines = yield* Queue.unbounded<string>();
        const settings = ConfigProvider.fromUnknown({ log: { filter: 'worker=loud' } });
        const options = yield* NodeTelemetry.environment({ ...baseOptions, loggers: [] }).pipe(Effect.provideService(ConfigProvider.ConfigProvider, settings));
        const system = Layer.succeed(SystemLog, { open: () => Effect.succeed((_, severity, message) => Queue.offerUnsafe(lines, `${severity} ${message()}`)) });
        yield* Effect.void.pipe(Effect.provide(NodeTelemetry.layerSystem(options).pipe(Layer.provide([system, SystemStatistics.layer]))));
        assert.deepStrictEqual(
            (yield* Queue.clear(lines)).map((line) => [line.startsWith('Warn setting value unrecognized'), line.includes('setting=log.filter'), line.includes('value="worker=loud"')]),
            [[true, true, true]],
        );
    }),
);

it.effect(
    'keeps printing logs when the system log refuses to open',
    Effect.fnUntraced(function* () {
        const failingSystemLog = Layer.mock(SystemLog)({ open: () => Effect.fail(PlatformError.systemError({ _tag: 'PermissionDenied', module: 'SystemLog', method: 'open' })) });
        const system = NodeTelemetry.layerSystem(baseOptions).pipe(Layer.provide([failingSystemLog, SystemStatistics.layer]));
        const records = yield* Effect.logInfo('running').pipe(Effect.provide(system), Effect.andThen(readLines));
        assert.deepStrictEqual(
            records.map(({ severity_text, attributes }) => [severity_text, attributes?.['exception.message']]),
            [
                ['WARN', 'PermissionDenied: SystemLog.open'],
                ['INFO', undefined],
            ],
        );
    }),
);
