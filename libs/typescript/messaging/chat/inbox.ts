import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, MESSAGING_OPERATION_TYPE_VALUE_PROCESS, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, Effect, Layer, Schedule, type Scope } from 'effect';
import { ChatEvent, ChatHandler } from 'effect/chat';
import { PersistedQueue } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

type Handle<E, R> = (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E, R>;

interface InboxOptions {
    readonly deliverSelf?: boolean | undefined;
    readonly boundaries?: OperationMetrics['boundaries'];
}

interface QueuedOptions extends InboxOptions {
    readonly name?: string | undefined;
    readonly concurrency?: number | undefined;
    readonly maxAttempts?: number | undefined;
    readonly retrySchedule?: Schedule.Schedule<unknown, number> | undefined;
    readonly reconnectSchedule?: Schedule.Schedule<unknown, PersistedQueue.PersistedQueueError> | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const accept = <A, E, R>(event: ChatEvent.ChatEvent, work: Effect.Effect<A, E, R>) =>
    Effect.catchCause(work, (cause) => (Cause.hasInterruptsOnly(cause) ? Effect.interrupt : Effect.logWarning('Chat event refused', cause).pipe(Effect.annotateLogs({ 'chat.event.key': ChatEvent.dedupeKey(event) }), Effect.andThen(ChatHandler.NotAccepted.make()))));

const measureEvents = <E, R>(handle: Handle<E, R>, { boundaries = { min: '5 millis', max: '10 minutes' } }: InboxOptions) => {
    const metrics = new OperationMetrics({ name: METRIC_MESSAGING_PROCESS_DURATION, boundaries, count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, unit: '{message}' }, attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'chat', [ATTR_MESSAGING_OPERATION_NAME]: MESSAGING_OPERATION_TYPE_VALUE_PROCESS } });
    return (event: ChatEvent.ChatEvent) => {
        const eventAttributes = { 'chat.platform': event.thread.platform, 'chat.event': event._tag };
        return Effect.annotateCurrentSpan({ ...metrics.attributes, ...eventAttributes }).pipe(Effect.andThen(accept(event, metrics.measure(Effect.asVoid(handle(event)), eventAttributes))));
    };
};

const Inbox = {
    layer: <E, R>(handle: Handle<E, R>, options: InboxOptions = {}) => ChatHandler.layer(measureEvents(handle, options), options),

    layerQueued: <E, R>(
        handle: Handle<E, R>,
        { name = 'chat-events', concurrency = 16, maxAttempts, retrySchedule, reconnectSchedule = Schedule.min([Schedule.exponential('1 second'), Schedule.spaced('1 minute')]).pipe(Schedule.jittered), ...options }: QueuedOptions = {},
    ): Layer.Layer<ChatHandler.ChatHandler, never, PersistedQueue.PersistedQueueFactory | Exclude<R, Scope.Scope>> =>
        Effect.gen(function* () {
            const queue = yield* PersistedQueue.make({ name, schema: ChatEvent.ChatEvent, maxAttempts, retrySchedule });
            const run = measureEvents(handle, options);
            const work = queue
                .take((event) => Effect.scoped(run(event)).pipe(Effect.withSpan('Inbox.handle')))
                .pipe(
                    Effect.catchTag('NotAccepted', () => Effect.void),
                    Effect.tapError((error) => Effect.logError('Chat event queue unavailable', Cause.fail(error))),
                    Effect.retry(reconnectSchedule),
                );
            return Layer.merge(
                ChatHandler.layer((event) => (event._tag === 'StopRequested' ? run(event) : accept(event, queue.offer(event, { id: ChatEvent.dedupeKey(event) })).pipe(Effect.asVoid)), options),
                work.pipe(Effect.forever, Effect.replicateEffect(concurrency, { concurrency: 'unbounded', discard: true }), Effect.forkScoped, Layer.effectDiscard),
            );
        }).pipe(Layer.unwrap),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inbox };
