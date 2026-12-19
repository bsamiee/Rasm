import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Boundaries } from '@rasm/metrics/measurement/boundaries';
import { Instrument } from '@rasm/metrics/measurement/instrument';
import { Operation } from '@rasm/metrics/measurement/operation';
import { Unit } from '@rasm/metrics/measurement/unit';
import { Cause, Effect, Schema } from 'effect';
import { ChatEvent, ChatHandler } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

interface IngressOptions {
    readonly maxPlatforms?: number | undefined;
    readonly boundaries?: Boundaries | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_MAX_PLATFORMS = 32;
const DEFAULT_DURATION_BOUNDARIES = Boundaries.logarithmic({ min: 0.005, max: 10, precision: 0.35 });

// --- [MODELS] --------------------------------------------------------------------------

const ChatEventTag = Schema.Literals(ChatEvent.ChatEvent.members.map((member) => member.fields._tag.schema.literal));

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeMetrics = ({ maxPlatforms = DEFAULT_MAX_PLATFORMS, boundaries = DEFAULT_DURATION_BOUNDARIES }: IngressOptions = {}) =>
    Operation.make({
        duration: { name: METRIC_MESSAGING_PROCESS_DURATION, boundaries },
        count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, unit: Unit.count('message') },
        attributes: Schema.Struct({ 'chat.platform': Instrument.capped(Schema.NonEmptyString, { max: maxPlatforms }), 'chat.event': ChatEventTag }),
        fixedAttributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'chat', [ATTR_MESSAGING_OPERATION_NAME]: 'process' },
    });

const metrics = makeMetrics();

const refuse = (subject: string, cause: unknown): Effect.Effect<never, ChatHandler.NotAccepted> => Effect.logWarning('Chat event refused', Cause.isCause(cause) ? cause : Cause.fail(cause)).pipe(Effect.annotateLogs({ 'chat.refusal.subject': subject }), Effect.andThen(ChatHandler.NotAccepted.make()));

const make = <E, R>(handle: (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E, R>, options?: IngressOptions) => {
    const operation = options?.maxPlatforms !== undefined || options?.boundaries !== undefined ? makeMetrics(options) : metrics;
    return (event: ChatEvent.ChatEvent): Effect.Effect<void, ChatHandler.NotAccepted, R> => {
        const attributes = { 'chat.platform': event.thread.platform, 'chat.event': event._tag };
        return Effect.annotateCurrentSpan({ ...operation.attributes, ...attributes }).pipe(
            Effect.andThen(operation.measure(Effect.asVoid(handle(event)), attributes)),
            Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.failCause(Cause.fromReasons(cause.reasons.filter(Cause.isInterruptReason))) : refuse(ChatEvent.dedupeKey(event), cause))),
        );
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ingress = {
    metrics,
    refuse,
    make,
    layer: <E, R>(handle: (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E, R>, options?: (NonNullable<Parameters<typeof ChatHandler.layer>[1]> & IngressOptions) | undefined) => ChatHandler.layer(make(handle, options), options),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ingress };
