import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, Effect } from 'effect';
import { ChatEvent, ChatHandler } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

const metrics = OperationMetrics.make({
    duration: { name: METRIC_MESSAGING_PROCESS_DURATION },
    count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES },
    attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'chat', [ATTR_MESSAGING_OPERATION_NAME]: 'process' },
});

const refuse = (subject: string, cause: unknown): Effect.Effect<never, ChatHandler.NotAccepted> => Effect.logWarning('Chat event refused', Cause.isCause(cause) ? cause : Cause.fail(cause)).pipe(Effect.annotateLogs({ 'chat.refusal.subject': subject }), Effect.andThen(ChatHandler.NotAccepted.make()));

const make =
    <E, R>(handle: (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E, R>) =>
    (event: ChatEvent.ChatEvent): Effect.Effect<void, ChatHandler.NotAccepted, R> => {
        const attributes = { 'chat.platform': event.thread.platform, 'chat.event': event._tag };
        return Effect.annotateCurrentSpan({ ...metrics.attributes, ...attributes }).pipe(
            Effect.andThen(metrics.measure(Effect.asVoid(handle(event)), attributes)),
            Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.failCause(Cause.fromReasons(cause.reasons.filter(Cause.isInterruptReason))) : refuse(ChatEvent.dedupeKey(event), cause))),
        );
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ingress = {
    metrics,
    refuse,
    make,
    layer: <E, R>(handle: (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E, R>, options?: Parameters<typeof ChatHandler.layer>[1]) => ChatHandler.layer(make(handle), options),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ingress };
