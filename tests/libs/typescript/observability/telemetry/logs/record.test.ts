import { Buffer } from 'node:buffer';
import { createRequire, getSourceMapsSupport, setSourceMapsSupport } from 'node:module';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { describe, expect, it } from '@effect/vitest';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Cause, Context, Effect, ErrorReporter, FileSystem, Formatter, Redactable, References, Schema, Tracer } from 'effect';
import { TestClock, TestConsole } from 'effect/testing';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRACE = '0123456789abcdef0123456789abcdef';
const SPAN = 'abcdef0123456789';

// --- [MODELS] --------------------------------------------------------------------------

const RecordLine = Schema.fromJsonString(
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

const capture = <A, E, R>(effect: Effect.Effect<A, E, R>, options: Partial<Parameters<typeof NodeTelemetry.layer>[0]> = {}) =>
    effect.pipe(
        Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'fixture' }, sdk: { spanProcessors: [], metricReaders: [], logRecordProcessors: [] }, level: 'Trace', ...options })),
        Effect.andThen(TestConsole.errorLines),
        Effect.flatMap(Effect.forEach((line) => Schema.decodeUnknownEffect(RecordLine)(line))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('structured log records', () => {
    it.effect('emits OTel timestamps, resource, annotations, and redacted message text', () =>
        Effect.gen(function* () {
            yield* TestClock.setTime(Date.UTC(2026, 0, 2, 3, 4, 5, 678));
            const secret: Redactable.Redactable = { [Redactable.symbolRedactable]: () => '[hidden]' };
            const records = yield* capture(Effect.logWarning('blocked', secret).pipe(Effect.annotateLogs({ attempt: 3 })), { resource: { serviceName: 'ingest', serviceVersion: '2.3', attributes: { region: 'west' } } });

            expect(records.at(-1)).toMatchObject({
                timestamp: '2026-01-02T03:04:05.678000Z',
                body: 'blocked [hidden]',
                scope: 'ingest',
                resource: { 'service.name': 'ingest', 'service.version': '2.3', region: 'west' },
                attributes: { attempt: 3 },
            });
        }),
    );

    it.effect.each([
        { level: 'Trace', text: 'TRACE', number: 1 },
        { level: 'Debug', text: 'DEBUG', number: 5 },
        { level: 'Info', text: 'INFO', number: 9 },
        { level: 'Warn', text: 'WARN', number: 13 },
        { level: 'Error', text: 'ERROR', number: 17 },
        { level: 'Fatal', text: 'FATAL', number: 21 },
    ] as const)('maps $level to OTel severity $number', ({ level, text, number }) =>
        Effect.gen(function* () {
            const records = yield* capture(Effect.logWithLevel(level)('event'));

            expect(records).toStrictEqual([expect.objectContaining({ severity_text: text, severity_number: number })]);
        }),
    );

    it.effect.each([
        { traceId: TRACE, spanId: SPAN, sampled: true, expected: { trace_id: TRACE, span_id: SPAN, trace_flags: '01' } },
        { traceId: TRACE, spanId: SPAN, sampled: false, expected: { trace_id: TRACE, span_id: SPAN, trace_flags: '00' } },
    ])('propagates sampled=$sampled trace context', ({ expected, ...span }) =>
        Effect.gen(function* () {
            const records = yield* capture(Effect.logInfo('remote').pipe(Effect.withParentSpan(Tracer.externalSpan(span))));

            expect(records).toStrictEqual([expect.objectContaining(expected)]);
        }),
    );

    it.effect.each([
        { traceId: '00000000000000000000000000000000', spanId: SPAN },
        { traceId: TRACE, spanId: '0000000000000000' },
        { traceId: 'not-a-trace', spanId: SPAN },
        { traceId: TRACE, spanId: 'not-a-span' },
        { traceId: TRACE, spanId: SPAN, annotations: Context.make(Tracer.DisablePropagation, true) },
    ])('omits invalid or disabled trace identifiers: $traceId / $spanId', (span) =>
        Effect.gen(function* () {
            const records = yield* capture(Effect.logInfo('remote').pipe(Effect.withParentSpan(Tracer.externalSpan(span))));

            expect(records).toHaveLength(1);
            expect(records.at(-1)).not.toHaveProperty('trace_id');
            expect(records.at(-1)).not.toHaveProperty('span_id');
            expect(records.at(-1)).not.toHaveProperty('trace_flags');
        }),
    );

    it.effect('walks a non-propagating child to a valid ancestor while preserving the child scope', () =>
        Effect.gen(function* () {
            const records = yield* capture(Effect.logInfo('work').pipe(Effect.withSpan('worker.child', { annotations: Context.make(Tracer.DisablePropagation, true) }), Effect.withParentSpan(Tracer.externalSpan({ traceId: TRACE, spanId: SPAN, sampled: false }))));

            expect(records).toStrictEqual([expect.objectContaining({ scope: 'worker.child', trace_id: TRACE, span_id: SPAN, trace_flags: '00' })]);
        }),
    );

    it.effect('adds stack frames only at warning and higher severity', () =>
        Effect.gen(function* () {
            const records = yield* capture(Effect.all([Effect.logInfo('quiet'), Effect.logError('loud')]).pipe(Effect.provideService(References.CurrentStackFrame, { name: 'dispatch', stack: () => 'Error\n    at dispatch (/fixture/source.ts:8:3)', parent: undefined })));

            expect(records.map((record) => [record.attributes['code.function.name'], record.attributes['code.stacktrace']])).toStrictEqual([
                [undefined, undefined],
                ['dispatch', 'Error\n    at dispatch (/fixture/source.ts:8:3)'],
            ]);
        }),
    );

    it.effect('resolves a generated warning frame to its original source coordinate using Node source maps', () =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const directory = yield* fs.makeTempDirectoryScoped().pipe(Effect.flatMap(fs.realPath));
            const generated = `${directory}/generated.cjs`;
            const source = `${directory}/original.ts`;
            const map = Buffer.from(Formatter.formatJson({ version: 3, file: 'generated.cjs', sources: ['original.ts'], names: [], mappings: 'AAKE' })).toString('base64');
            yield* fs.writeFileString(generated, `module.exports = 42;\n//# sourceMappingURL=data:application/json;base64,${map}\n`);
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    const before = getSourceMapsSupport();
                    setSourceMapsSupport(true);
                    return before;
                }),
                ({ enabled, ...options }) => Effect.sync(() => setSourceMapsSupport(enabled, options)),
            );
            const require = createRequire(pathToFileURL(generated));
            const loaded = yield* Effect.acquireRelease(
                Effect.sync((): unknown => require('./generated.cjs')),
                () =>
                    Effect.sync(() => {
                        Reflect.deleteProperty(require.cache, generated);
                    }),
            );

            expect(loaded).toBe(42);

            const records = yield* capture(Effect.logWarning('mapped').pipe(Effect.provideService(References.CurrentStackFrame, { name: 'mapped', stack: () => `Error\n    at mapped (${generated}:1:1)`, parent: undefined })));

            expect(records.at(-1)).toMatchObject({
                attributes: {
                    'code.stacktrace': `Error\n    at mapped (${pathToFileURL(source).href}:6:3)`,
                },
            });
        }).pipe(Effect.provide(layer)),
    );

    it.effect('bridges reported errors into exception attributes and retains their message', () =>
        Effect.gen(function* () {
            const records = yield* capture(Cause.die(new TypeError('malformed message')).pipe(ErrorReporter.report));

            expect(records.at(-1)).toMatchObject({
                attributes: {
                    'exception.type': 'TypeError',
                    'exception.message': 'malformed message',
                },
            });

            expect(records.at(-1)?.attributes['exception.stacktrace']).toContain('TypeError: malformed message');
        }),
    );

    it.effect('applies longest dot-boundary scope override before the fallback threshold', () =>
        Effect.gen(function* () {
            const records = yield* capture(
                Effect.all([
                    Effect.logDebug('parent').pipe(Effect.annotateLogs({ scope: 'worker' })),
                    Effect.logInfo('child suppressed').pipe(Effect.annotateLogs({ scope: 'worker.io.read' })),
                    Effect.logWarning('child accepted').pipe(Effect.annotateLogs({ scope: 'worker.io.read' })),
                    Effect.logDebug('unrelated').pipe(Effect.annotateLogs({ scope: 'workerish' })),
                    Effect.logError('fallback'),
                ]),
                { level: 'Error', filter: { worker: 'Debug', 'worker.io': 'Warn' } },
            );

            expect(records.map((record) => record.body)).toStrictEqual(['parent', 'child accepted', 'fallback']);
        }),
    );

    it.effect('uses a matching enclosing span when the child has no scope override', () =>
        Effect.gen(function* () {
            const records = yield* capture(Effect.logDebug('parent threshold').pipe(Effect.withSpan('unrelated'), Effect.withSpan('worker.io')), { level: 'Error', filter: { 'worker.io': 'Debug' } });

            expect(records).toStrictEqual([expect.objectContaining({ body: 'parent threshold', scope: 'unrelated' })]);
        }),
    );

    it.effect('gives an explicit scope annotation priority over a matching span', () =>
        Effect.gen(function* () {
            const records = yield* capture(Effect.all([Effect.logInfo('annotated').pipe(Effect.annotateLogs({ scope: 'worker.io' })), Effect.logInfo('span suppressed')]).pipe(Effect.withSpan('database')), { level: 'Error', filter: { 'worker.io': 'Info', database: 'Warn' } });

            expect(records).toHaveLength(1);
            expect(records.at(-1)).toMatchObject({ body: 'annotated', scope: 'database', attributes: { scope: 'worker.io' } });
        }),
    );

    it.effect('formats ordered system log fields including empty values, escapes, and invalid keys', () =>
        Effect.gen(function* () {
            const write = vi.fn<(category: string, severity: string, message: string) => void>();
            yield* Effect.logInfo('done').pipe(
                Effect.annotateLogs({ z: 'two words', 'bad key': 'a=b', empty: '', omitted: undefined, quote: 'a"b', alpha: 42, '': 'blank' }),
                Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'fixture' }, sdk: { spanProcessors: [], metricReaders: [], logRecordProcessors: [] }, sinks: [] })),
                Effect.provideService(SystemLog, { open: () => Effect.succeed((category, severity, message) => write(category, severity, message())) }),
            );

            expect(write).toHaveBeenCalledExactlyOnceWith('fixture', 'Info', expect.stringMatching(/^done _=blank alpha=42 bad_key="a=b" effect\.fiberId=\d+ empty="" quote="a\\"b" z="two words"$/u));
        }),
    );
});
