import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Data, Effect, type Metric } from 'effect';

// --- [SERVICES] ------------------------------------------------------------------------

class Delivery extends Data.Class<{
    readonly span: string;
    readonly metrics: OperationMetrics<Metric.Counter<number>>;
}> {
    // --- [CONSTRUCTORS]

    static readonly make = ({ operation, span, count, duration }: Pick<Delivery, 'span'> & Pick<Parameters<typeof OperationMetrics.make>[0], 'duration'> & { readonly operation: 'receive' | 'send'; readonly count: NonNullable<Parameters<typeof OperationMetrics.make>[0]['count']> }) =>
        new Delivery({ span, metrics: OperationMetrics.make({ duration, count, attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: operation } }) });

    // --- [OPERATIONS]

    measure<A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> {
        return this.metrics.measure(effect).pipe(Effect.withSpan(this.span, { attributes: this.metrics.attributes }, { captureStackTrace: false }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Delivery };
