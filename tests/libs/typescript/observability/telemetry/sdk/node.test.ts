import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { describe, expect, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { diag, logs } from '@opentelemetry/api';
import { InMemoryLogRecordExporter, LoggerProvider, SimpleLogRecordProcessor } from '@opentelemetry/sdk-logs';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Array, Effect, Exit, FileSystem, Logger, Predicate, Record, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const env = (values: Readonly<Record<string, string | undefined>>) =>
    Effect.sync(() => {
        Record.toEntries({ OTEL_CONFIG_FILE: undefined, OTEL_SERVICE_NAME: 'test-fixture', OTEL_SDK_DISABLED: 'false', OTEL_LOGS_EXPORTER: 'none', OTEL_TRACES_EXPORTER: 'none', OTEL_METRICS_EXPORTER: 'none', ...values }).forEach(([key, value]) => {
            vi.stubEnv(key, value);
        });
    });

const capture = () => {
    const emit = vi.fn<(entry: Logger.Options<unknown>) => void>();
    return { emit, sinks: [Logger.make(emit)] };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Node telemetry SDK', () => {
    it.effect('extracts W3C parent trace context and percent-decoded baggage from the process environment', () =>
        Effect.gen(function* () {
            yield* env({ TRACEPARENT: '00-0123456789abcdef0123456789abcdef-abcdef0123456789-00', BAGGAGE: 'tenant=acme%20corp;ttl=30' });
            yield* Effect.gen(function* () {
                const parent = yield* Effect.serviceOption(Tracer.ParentSpan);
                const baggage = yield* HttpTraceContext.CurrentBaggage;

                expect(parent).toMatchObject({ _tag: 'Some', value: { traceId: '0123456789abcdef0123456789abcdef', spanId: 'abcdef0123456789', sampled: false } });
                expect(baggage.get('tenant')).toStrictEqual({ value: 'acme corp', properties: 'ttl=30' });
            }).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'receiver' }, sinks: [] })));
        }),
    );

    it.live('deduplicates diagnostics by level and message, evicts the oldest entry after 256 distinct messages, and releases its provider', () =>
        Effect.gen(function* () {
            yield* env({});
            const previousReport = process.report.filename;
            const records = new InMemoryLogRecordExporter();
            const { emit, sinks } = capture();
            yield* Effect.gen(function* () {
                yield* Effect.logInfo('application log');
                diag.warn('repeated');
                diag.warn('repeated');
                diag.error('repeated');
                Array.makeBy(256, (index) => diag.warn(`uniquely-numbered-${index}`));
                diag.warn('repeated');
                const provider = logs.getLoggerProvider();

                assertInstanceOf(provider, LoggerProvider);

                yield* Effect.promise(() => provider.forceFlush());

                expect(records.getFinishedLogRecords().map(({ body }) => body)).toContain('application log');
            }).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'diagnostic-fixture' }, sinks, sdk: { logLevel: 'WARN', spanProcessors: [], metricReaders: [], logRecordProcessors: [new SimpleLogRecordProcessor({ exporter: records })] } })));

            expect(emit.mock.calls.filter(([entry]) => Array.ensure(entry.message)[0] === 'repeated').map(([entry]) => entry.logLevel)).toStrictEqual(['Warn', 'Error', 'Warn']);
            expect(process.report.filename).toBe(previousReport);

            const replacement = yield* Effect.acquireRelease(
                Effect.sync(() => new LoggerProvider()),
                (provider) => Effect.promise(() => provider.shutdown()),
            );
            const registered = yield* Effect.acquireRelease(
                Effect.sync(() => logs.setGlobalLoggerProvider(replacement)),
                (owned) => (owned ? Effect.sync(() => logs.disable()) : Effect.void),
            );

            expect(registered).toBe(true);
            expect(logs.getLoggerProvider()).toBe(replacement);
        }),
    );

    it.live('honors disabled declarative configuration ahead of environment SDK overrides and retains local logging', () =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const directory = yield* fs.makeTempDirectoryScoped();
            const file = `${directory}/otel.yaml`;
            yield* fs.writeFileString(file, 'file_format: "1.0"\ndisabled: true\n');
            yield* env({ OTEL_CONFIG_FILE: file });
            const before = logs.getLoggerProvider();
            const { emit, sinks } = capture();
            const exporter = yield* Effect.acquireRelease(
                Effect.sync(() => new InMemoryLogRecordExporter()),
                (held) => Effect.promise(() => held.shutdown()),
            );
            yield* Effect.gen(function* () {
                expect(logs.getLoggerProvider()).toBe(before);

                yield* Effect.logInfo('local remains');

                expect(exporter.getFinishedLogRecords()).toStrictEqual([]);
            }).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'declarative' }, sinks, sdk: { logRecordProcessors: [new SimpleLogRecordProcessor({ exporter })] } })));

            expect(emit.mock.calls.flatMap(([entry]) => Array.ensure(entry.message).filter(Predicate.isString))).toContain('local remains');
            expect(logs.getLoggerProvider()).toBe(before);
            expect(exporter.getFinishedLogRecords()).toStrictEqual([]);
        }).pipe(Effect.provide(layer)),
    );

    it.each([
        { exit: Exit.interrupt(1), code: 0 },
        { exit: Exit.die(new Error('failed')), code: 1 },
    ])('converts process termination to code $code', ({ exit, code }) => {
        const onExit = vi.fn<(code: number) => void>();
        NodeTelemetry.teardown(exit, onExit);

        expect(onExit).toHaveBeenCalledExactlyOnceWith(code);
    });
});
