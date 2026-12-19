import { Buffer } from 'node:buffer';
import { createRequire, getSourceMapsSupport, setSourceMapsSupport } from 'node:module';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Cause, Context, Effect, ErrorReporter, FileSystem, Formatter, Layer, Path, PlatformError, Predicate, Queue, Redactable, References, Schema, Struct, Tracer } from 'effect';
import { TestClock, TestConsole } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRACE = '0123456789abcdef0123456789abcdef';
const SPAN = 'abcdef0123456789';

// --- [MODELS] --------------------------------------------------------------------------

const Line = Schema.fromJsonString(
    Schema.Struct({
        timestamp: Schema.String,
        severity_text: Schema.String,
        severity_number: Schema.Int,
        body: Schema.String,
        scope: Schema.optionalKey(Schema.String),
        trace_id: Schema.optionalKey(Schema.String),
        span_id: Schema.optionalKey(Schema.String),
        trace_flags: Schema.optionalKey(Schema.String),
        attributes: Schema.Record(Schema.String, Schema.Unknown),
        resource: Schema.Record(Schema.String, Schema.Unknown),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const printed = <A, E, R>(effect: Effect.Effect<A, E, R>, options?: Partial<Parameters<typeof NodeTelemetry.layer>[0]>) =>
    effect.pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, metrics: false, sdk: { spanProcessors: [], logRecordProcessors: [] }, level: 'Trace', ...options })), Effect.andThen(TestConsole.errorLines), Effect.flatMap(Effect.forEach((line) => Schema.decodeUnknownEffect(Line)(line))));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'prints the time, annotations and resource of a log, hiding redacted values',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(Date.UTC(2026, 0, 2, 3, 4, 5, 678));
        const secret: Redactable.Redactable = { [Redactable.symbolRedactable]: () => '[hidden]' };
        const records = yield* printed(Effect.logWarning('blocked', secret).pipe(Effect.annotateLogs({ attempt: 3 })), { resource: { serviceName: 'ingest', serviceVersion: '2.3', attributes: { region: 'west' } } });
        assert.lengthOf(records, 1);
        assert.containSubset(records, [{ timestamp: '2026-01-02T03:04:05.678000Z', body: 'blocked [hidden]', scope: 'ingest', attributes: { attempt: 3 }, resource: { 'service.name': 'ingest', 'service.version': '2.3', region: 'west' } }]);
    }),
);

it.effect(
    'numbers each level by the OpenTelemetry severity ranges',
    Effect.fnUntraced(function* () {
        const records = yield* printed(Effect.forEach(['Trace', 'Debug', 'Info', 'Warn', 'Error', 'Fatal'] as const, (level) => Effect.logWithLevel(level)('event')));
        assert.deepStrictEqual(
            records.map((record) => [record.severity_text, record.severity_number]),
            [
                ['TRACE', 1],
                ['DEBUG', 5],
                ['INFO', 9],
                ['WARN', 13],
                ['ERROR', 17],
                ['FATAL', 21],
            ],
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
        const records = yield* printed(Effect.logInfo('remote').pipe(Effect.withParentSpan(Tracer.externalSpan(span))));
        assert.deepStrictEqual(records.map(Struct.pick(['trace_id', 'span_id', 'trace_flags'])), [expected]);
    }),
);

it.effect(
    'takes the trace context of the nearest propagating ancestor and keeps the span as the scope',
    Effect.fnUntraced(function* () {
        const records = yield* printed(Effect.logInfo('work').pipe(Effect.withSpan('worker.child', { annotations: Context.make(Tracer.DisablePropagation, true) }), Effect.withParentSpan(Tracer.externalSpan({ traceId: TRACE, spanId: SPAN, sampled: false }))));
        assert.deepStrictEqual(records.map(Struct.pick(['scope', 'trace_id', 'span_id', 'trace_flags'])), [{ scope: 'worker.child', trace_id: TRACE, span_id: SPAN, trace_flags: '00' }]);
    }),
);

it.effect(
    'names the calling code of a log from warning severity on',
    Effect.fnUntraced(function* () {
        const stack = 'Error\n    at dispatch (/srv/ingest.ts:8:3)';
        const records = yield* printed(Effect.all([Effect.logInfo('quiet'), Effect.logWarning('loud')]).pipe(Effect.provideService(References.CurrentStackFrame, { name: 'dispatch', stack: () => stack, parent: undefined })));
        assert.deepStrictEqual(
            records.map(({ body, attributes }) => [body, attributes['code.function.name'], attributes['code.stacktrace']]),
            [
                ['quiet', undefined, undefined],
                ['loud', 'dispatch', stack],
            ],
        );
    }),
);

it.effect(
    'prints the original position of a frame in a module with a source map',
    Effect.fnUntraced(function* () {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const directory = yield* fs.makeTempDirectoryScoped().pipe(Effect.flatMap(fs.realPath));
        const generated = path.join(directory, 'generated.cjs');
        const original = path.join(directory, 'original.ts');
        const [module, source] = yield* Effect.all([path.toFileUrl(generated), path.toFileUrl(original)]);
        const map = Buffer.from(Formatter.formatJson({ version: 3, sources: [path.relative(directory, original)], names: [], mappings: 'AAKE' })).toString('base64');
        yield* fs.writeFileString(generated, `module.exports = 42;\n//# sourceMappingURL=data:application/json;base64,${map}\n`);
        yield* Effect.acquireRelease(Effect.sync(getSourceMapsSupport), ({ enabled, ...options }) => Effect.sync(() => setSourceMapsSupport(enabled, options)));
        yield* Effect.sync(() => {
            setSourceMapsSupport(true);
            createRequire(module)(generated);
        });
        const records = yield* printed(Effect.logWarning('mapped').pipe(Effect.provideService(References.CurrentStackFrame, { name: 'mapped', stack: () => `Error\n    at mapped (${generated}:1:1)`, parent: undefined })));
        assert.deepStrictEqual(
            records.map(({ attributes }) => attributes['code.stacktrace']),
            [`Error\n    at mapped (${source.href}:6:3)`],
        );
    }, Effect.provide(layer)),
);

it.effect(
    'prints a reported error with its type, message and stack trace',
    Effect.fnUntraced(function* () {
        const records = yield* printed(Cause.die(new TypeError('malformed message')).pipe(ErrorReporter.report));
        assert.deepStrictEqual(
            records.map(({ body, attributes }) => [body, attributes['exception.type'], attributes['exception.message']]),
            [['malformed message', 'TypeError', 'malformed message']],
        );
        assert.isTrue(records.every(({ attributes }) => Predicate.isString(attributes['exception.stacktrace']) && attributes['exception.stacktrace'].startsWith('TypeError: malformed message\n    at ')));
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
        const records = yield* printed(Effect.asVoid(logs), { level: 'Error', filter });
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
            Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, metrics: false, sdk: { spanProcessors: [], logRecordProcessors: [] }, sinks: [] })),
            Effect.provideService(SystemLog, { open: () => Effect.succeed((category, severity, message) => Queue.offerUnsafe(lines, [category, severity, message()])) }),
        );
        assert.deepStrictEqual(yield* Queue.clear(lines), [['ingest', 'Info', `done _=blank alpha=42 bad_key="a=b" effect.fiberId=${fiberId} empty="" quote="a\\"b" z="two words"`]]);
    }),
);

it.effect(
    'keeps printing logs when the system log refuses to open',
    Effect.fnUntraced(function* () {
        const refused = Layer.mock(SystemLog)({ open: () => Effect.fail(PlatformError.systemError({ _tag: 'PermissionDenied', module: 'SystemLog', method: 'open' })) });
        const records = yield* printed(Effect.logInfo('running')).pipe(Effect.provide(refused));
        assert.deepStrictEqual(
            records.map(({ severity_text, attributes }) => [severity_text, attributes['exception.message']]),
            [
                ['WARN', 'PermissionDenied: SystemLog.open'],
                ['INFO', undefined],
            ],
        );
    }),
);
