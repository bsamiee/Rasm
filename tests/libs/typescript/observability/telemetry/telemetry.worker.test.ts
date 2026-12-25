import { assert, it } from '@effect/vitest';
import { BrowserTelemetry } from '@rasm/telemetry/telemetry.browser';
import { Effect, Metric, Queue } from 'effect';
import { OtlpExporter } from 'effect/observability';
import { collector } from '#/collector';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'sends logs, spans and metrics where there is no document, none recorded before consent, and counts what its queues refuse',
    Effect.fnUntraced(
        function* () {
            const { address, requests } = yield* collector;
            const batchProcessorConfig = { maxQueueSize: 2, scheduledDelayMillis: 3_600_000 };
            const telemetry = BrowserTelemetry.layer({ resource: { serviceName: 'shop' }, loggers: [], consent: false, baseUrl: `${address}/otlp/`, headers: { Authorization: 'Bearer page' }, logs: { headers: { authorization: 'Bearer logs' } }, metrics: { fiberMetrics: false }, batchProcessorConfig });
            const record = Effect.fnUntraced(function* (moment: string) {
                yield* Effect.replicateEffect(Effect.logInfo(`log ${moment}`), 3);
                yield* Effect.withSpan(Effect.void, `span ${moment}`);
                yield* Metric.update(Metric.counter('worker.messages'), 1);
            });
            const droppedLogCounts = yield* Effect.gen(function* () {
                yield* record('before');
                yield* BrowserTelemetry.use(({ enable }) => enable);
                yield* record('during');
                yield* OtlpExporter.Flusher.use(({ flush }) => flush);
                return (yield* Metric.snapshot).flatMap(({ id, state }) => (id === 'otel.sdk.processor.log.processed' && 'count' in state ? [state.count] : []));
            }).pipe(Effect.provide(telemetry));
            const texts = ['log before', 'span before', 'log during', 'span during', 'worker.messages'];
            assert.sameDeepMembers(
                (yield* Queue.clear(requests)).slice(0, 3).map(({ path, headers, body }) => [path, headers['authorization'], ...texts.filter((text) => body.includes(text))]),
                [
                    ['/otlp/v1/logs', 'Bearer logs', 'log during'],
                    ['/otlp/v1/traces', 'Bearer page', 'span during'],
                    ['/otlp/v1/metrics', 'Bearer page', 'worker.messages'],
                ],
            );
            assert.deepStrictEqual(droppedLogCounts, [2]);
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
