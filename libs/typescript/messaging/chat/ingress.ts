import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, MESSAGING_OPERATION_TYPE_VALUE_PROCESS, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Operation } from '@rasm/metrics/operation';
import { Cause, Effect, Metric } from 'effect';
import { ChatEvent, ChatHandler } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

interface IngressOptions {
    readonly maxPlatforms?: number | undefined;
    readonly boundaries?: readonly number[] | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const labels = (event: ChatEvent.ChatEvent) => ({ 'chat.platform': event.thread.platform, 'chat.event': event._tag });
const makeMetrics = ({ maxPlatforms = 32, boundaries = Operation.relativeBoundaries({ min: 0.005, max: 10, precision: 0.35 }) }: IngressOptions = {}) =>
    Operation.make(
        { duration: Operation.duration(METRIC_MESSAGING_PROCESS_DURATION, boundaries), count: Metric.counter(METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, { incremental: true, attributes: { unit: '{message}' } }) },
        { attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'chat', [ATTR_MESSAGING_OPERATION_NAME]: MESSAGING_OPERATION_TYPE_VALUE_PROCESS }, labels, limits: { 'chat.platform': maxPlatforms } },
    );

const metrics = makeMetrics();

const refuse = (subject: string, cause: unknown): Effect.Effect<never, ChatHandler.NotAccepted> => Effect.logWarning('Chat event refused', Cause.isCause(cause) ? cause : Cause.fail(cause)).pipe(Effect.annotateLogs({ 'chat.refusal.subject': subject }), Effect.andThen(ChatHandler.NotAccepted.make()));

const make = <E, R>(handle: (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E, R>, options?: IngressOptions) => {
    const operation = options === undefined ? metrics : makeMetrics(options);
    return (event: ChatEvent.ChatEvent): Effect.Effect<void, ChatHandler.NotAccepted, R> =>
        Effect.annotateCurrentSpan({ ...operation.attributes, ...labels(event) }).pipe(
            Effect.andThen(operation.measure(Effect.asVoid(handle(event)), event)),
            Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.failCause(Cause.fromReasons(cause.reasons.filter(Cause.isInterruptReason))) : refuse(ChatEvent.dedupeKey(event), cause))),
        );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ingress = { metrics, refuse, make, layer: <E, R>(handle: (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E, R>, options?: NonNullable<Parameters<typeof ChatHandler.layer>[1]> & IngressOptions) => ChatHandler.layer(make(handle, options), options) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ingress };
