import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME } from '@opentelemetry/semantic-conventions/incubating';
import { Cause, Duration, Effect, Exit, Metric, Predicate, type Schema } from 'effect';
import { PersistedQueue } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

type QueueWorkerOptions<Item, E, EDL, RDL> = Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
    readonly concurrency?: number | undefined;
    readonly onDeadLetter?: ((item: Item, cause: Cause.Cause<E>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const defaultMaxAttempts = 10;
const durationBoundaries = [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10];

// --- [OPERATIONS] ----------------------------------------------------------------------

const telemetry = (options: { readonly span: string; readonly operation: 'receive' | 'send'; readonly count: { readonly name: string; readonly description: string }; readonly duration: { readonly name: string; readonly description: string } }) => {
    const messages = Metric.counter(options.count.name, { description: options.count.description, incremental: true });
    const duration = Metric.mapInput(Metric.histogram(options.duration.name, { description: options.duration.description, boundaries: durationBoundaries }), Duration.toSeconds);
    const baseAttributes = {
        [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook',
        [ATTR_MESSAGING_OPERATION_NAME]: options.operation,
    } as const;
    const measure = Effect.fn(options.span, { captureStackTrace: false })(function* <A, E, R>(effect: Effect.Effect<A, E, R>) {
        const [elapsed, exit] = yield* effect.pipe(Effect.exit, Effect.timed);
        const attributes = Exit.match(exit, {
            onSuccess: (): Readonly<Record<string, string>> => baseAttributes,
            onFailure: (cause): Readonly<Record<string, string>> => {
                if (Cause.hasInterruptsOnly(cause)) {
                    return { ...baseAttributes, [ATTR_ERROR_TYPE]: 'cancelled' };
                }
                const squashed = Cause.squash(cause);
                return {
                    ...baseAttributes,
                    [ATTR_ERROR_TYPE]: Predicate.hasProperty(squashed, '_tag') && Predicate.isString(squashed._tag) ? squashed._tag : ERROR_TYPE_VALUE_OTHER,
                };
            },
        });
        yield* Metric.update(Metric.withAttributes(messages, attributes), 1);
        yield* Metric.update(Metric.withAttributes(duration, attributes), elapsed);
        return yield* exit;
    });
    return { messages, duration, measure } as const;
};

const positiveInteger = (name: string, value: number): Effect.Effect<number, Cause.IllegalArgumentError> => (Number.isInteger(value) && value >= 1 ? Effect.succeed(value) : new Cause.IllegalArgumentError(`${name} must be an integer >= 1, received ${value}`));

const workers = Effect.fnUntraced(function* <S extends Schema.Top, Item, E, R, EDL = never, RDL = never>(
    schema: S,
    toItem: (value: S['Type'], id: string) => Item,
    handle: (item: Item, attempts: number) => Effect.Effect<unknown, E, R>,
    options: QueueWorkerOptions<Item, E, EDL, RDL> & { readonly failureMessage: string },
) {
    const { concurrency: rawConcurrency = 1, onDeadLetter, failureMessage, ...queueOptions } = options;
    const count = yield* positiveInteger('concurrency', rawConcurrency);
    const maxAttempts = yield* positiveInteger('maxAttempts', queueOptions.maxAttempts ?? defaultMaxAttempts);
    const queue = yield* PersistedQueue.make({ ...queueOptions, maxAttempts, schema });
    const worker = queue
        .take((value, { id, attempts }) => {
            const item = toItem(value, id);
            const attempt = handle(item, attempts);
            if (onDeadLetter === undefined || attempts < maxAttempts) {
                return attempt;
            }
            return Effect.tapCauseIf(attempt, Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(onDeadLetter(item, cause, attempts), { log: 'Warn', message: `${queueOptions.name}: dead-letter handler failed` }));
        })
        .pipe(Effect.ignoreCause({ log: 'Warn', message: `${queueOptions.name}: ${failureMessage}` }), Effect.forever);
    yield* Effect.replicateEffect(Effect.forkScoped(worker), count, { discard: true });
    return queue;
});

const Delivery = { telemetry, positiveInteger, workers } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Delivery };
