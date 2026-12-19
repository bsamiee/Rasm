import { Context, Effect, Metric, type Record } from 'effect';
import type { OtlpMetrics } from 'effect/observability';

// --- [TYPES] ---------------------------------------------------------------------------

type MeterLifetime = 'ephemeral' | 'service';

// --- [SERVICES] ------------------------------------------------------------------------

class Meter extends Context.Service<Meter>()('@rasm/metrics/meter', {
    make: Effect.fnUntraced(function* (options?: {
        readonly lifetime?: MeterLifetime | undefined;
        readonly temporality?: OtlpMetrics.AggregationTemporality | undefined;
        readonly resource?: { readonly serviceName?: string | undefined; readonly serviceVersion?: string | undefined; readonly attributes?: Record.ReadonlyRecord<string, unknown> | undefined } | undefined;
        readonly isolated?: boolean | undefined;
        readonly registry?: Metric.MetricRegistry | undefined;
        readonly active?: boolean | undefined;
        readonly flush?: Effect.Effect<void> | undefined;
    }): Effect.fn.Return<{
        readonly registry: Metric.MetricRegistry;
        readonly resource: { readonly serviceName?: string | undefined; readonly serviceVersion?: string | undefined; readonly attributes: Record.ReadonlyRecord<string, unknown> };
        readonly temporality: OtlpMetrics.AggregationTemporality;
        readonly lifetime: MeterLifetime;
        readonly active: boolean;
        readonly snapshot: Effect.Effect<readonly Metric.Metric.Snapshot[]>;
        readonly flush: Effect.Effect<void>;
        readonly observe: <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E, R>;
    }> {
        const lifetime = options?.lifetime ?? 'service';
        const temporality = options?.temporality ?? (lifetime === 'ephemeral' ? 'delta' : 'cumulative');
        const isolated = options?.isolated ?? lifetime === 'ephemeral';
        const registry: Metric.MetricRegistry = options?.registry ?? (isolated ? new Map() : yield* Metric.MetricRegistry);
        return {
            registry,
            resource: { ...(options?.resource?.serviceName !== undefined && { serviceName: options.resource.serviceName }), ...(options?.resource?.serviceVersion !== undefined && { serviceVersion: options.resource.serviceVersion }), attributes: options?.resource?.attributes ?? {} },
            temporality,
            lifetime,
            active: options?.active ?? false,
            snapshot: Metric.snapshot.pipe(Effect.provideService(Metric.MetricRegistry, registry)),
            flush: options?.flush ?? Effect.void,
            observe: <A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> => Effect.provideService(effect, Metric.MetricRegistry, registry),
        };
    }),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Meter };
