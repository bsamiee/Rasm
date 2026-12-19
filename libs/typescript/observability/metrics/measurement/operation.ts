import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Array, Cause, Clock, Data, Duration, Effect, Exit, Metric, Option, Predicate, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import type { Boundaries } from '#/measurement/boundaries';
import { Instrument } from '#/measurement/instrument';
import type { Unit } from '#/measurement/unit';

// --- [TYPES] ---------------------------------------------------------------------------

type EncodableSchema = Schema.Codec<unknown, unknown, unknown, never>;
type BoundedSchema<S extends EncodableSchema> = NonNullable<Instrument<'histogram', number, Metric.HistogramState, S>['schema'][typeof Instrument.capSymbol]>;
type AttributeArgs<S extends EncodableSchema> = {} extends S['Type'] ? readonly [attributes?: S['Type']] : readonly [attributes: S['Type']];

interface ErrorTypeOptions {
    readonly unwrapReason?: boolean | undefined;
    readonly interrupted?: string | undefined;
}

interface CountDescriptor {
    readonly name: string;
    readonly description?: string | undefined;
    readonly unit?: Unit | undefined;
}

interface OperationOptions<S extends EncodableSchema> {
    readonly duration: { readonly name: string; readonly description?: string | undefined; readonly boundaries: Boundaries; readonly unit?: typeof Unit.Time.Type | undefined };
    readonly count?: CountDescriptor | undefined;
    readonly attributes?: (S & BoundedSchema<S>) | undefined;
    readonly maxCardinality?: bigint | undefined;
    readonly fixedAttributes?: Metric.Metric.AttributeSet | undefined;
    readonly exitAttributes?: ((exit: Exit.Exit<unknown, unknown>) => Metric.Metric.AttributeSet) | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const EMPTY_SCHEMA = Schema.Struct({});
const hasTaggedReason = Schema.is(Schema.Struct({ reason: Schema.Struct({ _tag: Schema.NonEmptyString }) }));

// --- [SERVICES] ------------------------------------------------------------------------

class Operation<S extends EncodableSchema = typeof EMPTY_SCHEMA, Count extends Metric.Counter<number> | undefined = undefined> extends Data.Class<{
    readonly duration: Metric.Histogram<Duration.Duration>;
    readonly count: Count;
    readonly attributes: Metric.Metric.AttributeSet;
    readonly exitAttributes: (exit: Exit.Exit<unknown, unknown>) => Metric.Metric.AttributeSet;
    readonly encodeAttributes: (value: S['Type'], registry: Metric.MetricRegistry) => Metric.Metric.AttributeSet;
}> {
    // --- [CLASSIFICATION]

    static readonly errorType = (cause: Cause.Cause<unknown>, { unwrapReason = false, interrupted = 'canceled' }: ErrorTypeOptions = {}): string => {
        const value = cause.pipe(Cause.findError, Result.orElse(Cause.findDefect), Result.getOrUndefined);
        return Option.liftPredicate(cause, Cause.hasInterruptsOnly).pipe(
            Option.as(interrupted),
            Option.orElse(() => (unwrapReason ? Option.liftPredicate(value, hasTaggedReason).pipe(Option.map(({ reason }) => reason._tag)) : Option.none())),
            Option.orElse(() => Option.liftPredicate(value, Predicate.hasProperty('_tag')).pipe(Option.map(Struct.get('_tag')), Option.filter(Predicate.isString), Option.filter(String.isNonEmpty))),
            Option.orElse(() => Option.liftPredicate(value, Predicate.isError).pipe(Option.map(Struct.get('name')), Option.filter(String.isNonEmpty))),
            Option.getOrElse(() => ERROR_TYPE_VALUE_OTHER),
        );
    };

    static readonly failureAttributes = (exit: Exit.Exit<unknown, unknown>, options?: ErrorTypeOptions): Metric.Metric.AttributeSet => Exit.match(exit, { onSuccess: Record.empty, onFailure: (cause) => ({ [ATTR_ERROR_TYPE]: Operation.errorType(cause, options) }) });

    // --- [CONSTRUCTORS]

    static make<Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: OperationOptions<Attrs> & { readonly count: CountDescriptor }): Operation<Attrs, Metric.Counter<number>>;
    static make<Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: OperationOptions<Attrs> & { readonly count?: undefined }): Operation<Attrs, undefined>;
    static make<Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: OperationOptions<Attrs>): Operation<Attrs, Metric.Counter<number> | undefined>;
    static make<Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: OperationOptions<Attrs>): Operation<Attrs, Metric.Counter<number> | undefined> {
        const durationInstrument = Instrument.histogram<typeof Unit.Time.Type, Attrs>({ name: options.duration.name, description: options.duration.description, unit: options.duration.unit ?? 's', boundaries: options.duration.boundaries, attributes: options.attributes, maxCardinality: options.maxCardinality });
        return new Operation<Attrs, Metric.Counter<number> | undefined>({
            duration: durationInstrument.metric,
            count: UndefinedOr.map(options.count, ({ name, description, unit }) => Instrument.counter({ name, description, unit: unit ?? '1' }).metric),
            attributes: options.fixedAttributes ?? Record.empty(),
            exitAttributes: options.exitAttributes ?? Operation.failureAttributes,
            encodeAttributes: (value, registry) => durationInstrument.encode(value, registry),
        });
    }

    // --- [OPERATIONS]

    record(elapsed: Duration.Duration, exit: Exit.Exit<unknown, unknown>, ...args: AttributeArgs<S>): Effect.Effect<void> {
        const exitAttributes = this.exitAttributes(exit);
        const update = Effect.all([...Array.fromNullishOr(this.count).map(Metric.update(1)), Metric.update(this.duration, elapsed)], { discard: true });
        return UndefinedOr.match(args[0], {
            onUndefined: () => Effect.updateService(update, Metric.CurrentMetricAttributes, (current) => ({ ...current, ...this.attributes, ...exitAttributes })),
            onDefined: (value) => Metric.MetricRegistry.use((registry) => Effect.updateService(update, Metric.CurrentMetricAttributes, (current) => ({ ...current, ...this.attributes, ...this.encodeAttributes(value, registry), ...exitAttributes }))),
        });
    }

    measure<A, E, R>(effect: Effect.Effect<A, E, R>, ...args: AttributeArgs<S>): Effect.Effect<A, E, R> {
        return Clock.clockWith((clock) => {
            const started = clock.monotonicTimeNanosUnsafe();
            return Effect.onExit(effect, (exit) => this.record(Duration.nanos(clock.monotonicTimeNanosUnsafe() - started), exit, ...args));
        });
    }

    measureStream<A, E, R>(stream: Stream.Stream<A, E, R>, ...args: AttributeArgs<S>): Stream.Stream<A, E, R> {
        return Stream.unwrap(
            Clock.Clock.useSync((clock) => {
                const started = clock.monotonicTimeNanosUnsafe();
                return Stream.onExit(stream, (exit) => this.record(Duration.nanos(clock.monotonicTimeNanosUnsafe() - started), exit, ...args));
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Operation };
