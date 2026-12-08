import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/operation-metrics';
import { Cause, Effect } from 'effect';
import { ChatEvent, ChatHandler } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

const metrics = OperationMetrics.make({
    duration: { name: METRIC_MESSAGING_PROCESS_DURATION, description: 'Duration of chat event ingestion and processing in seconds', boundaries: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10] },
    count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, description: 'Number of chat events consumed' },
    attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'chat', [ATTR_MESSAGING_OPERATION_NAME]: 'process' },
});

const refuse = (subject: string, cause: unknown): Effect.Effect<never, ChatHandler.NotAccepted> => Effect.logWarning('Chat event refused', cause).pipe(Effect.annotateLogs({ 'chat.refusal.subject': subject }), Effect.andThen(ChatHandler.NotAccepted.make()));

const make =
    <E, R>(handle: (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E, R>) =>
    (event: ChatEvent.ChatEvent): Effect.Effect<void, ChatHandler.NotAccepted, R> => {
        const attributes = { 'chat.platform': event.thread.platform, 'chat.event': event._tag };
        return metrics.measure(Effect.asVoid(handle(event)), attributes).pipe(
            Effect.withSpan('Chat.ingress', { attributes: { ...metrics.attributes, ...attributes } }, { captureStackTrace: false }),
            Effect.catchCause((cause) => refuse(ChatEvent.dedupeKey(event), Cause.pretty(cause))),
        );
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ingress = {
    metrics,
    refuse,
    make,
    layer: <E, R>({ handle, deliverSelf }: { readonly handle: (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E, R>; readonly deliverSelf?: boolean | undefined }) => ChatHandler.layer(make(handle), { deliverSelf }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ingress };
