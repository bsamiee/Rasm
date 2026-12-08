import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME } from '@opentelemetry/semantic-conventions/incubating';
import { HttpBinding } from '@rasm/cloudevents/binding/http';
import { HttpSecurityError } from '@rasm/http/errors';
import { OperationMetrics } from '@rasm/telemetry/operation-metrics';
import { Cause, Data, DateTime, Duration, Effect, Function, Match, type Metric, Option, Schema, SchemaTransformation } from 'effect';
import type { HttpClientRequest } from 'effect/http';
import { Host } from 'effect/net';

// --- [SERVICES] ------------------------------------------------------------------------

class Delivery extends Data.Class<{
    readonly span: string;
    readonly metrics: OperationMetrics<Metric.Counter<number>>;
}> {
    // --- [VALIDATION]

    static readonly Origin = Schema.Trim.pipe(
        Schema.decodeTo(Schema.DomainNameFromString),
        Schema.check(Schema.makeFilter((name) => name !== '.', { expected: 'a domain name below the root' })),
        Schema.decodeTo(Schema.toType(Schema.DomainName), SchemaTransformation.transform({ decode: Host.toRelative, encode: Function.identity })),
    );

    static readonly NonNegativeDuration = Schema.Duration.check(Schema.makeIsGreaterThanOrEqualTo({ order: Duration.Order })(Duration.zero));

    static readonly EpochSeconds = Schema.Natural.pipe(Schema.decodeTo(Schema.DateTimeUtcFromMillis, SchemaTransformation.transform({ decode: (seconds) => seconds * 1000, encode: (millis) => Math.floor(millis / 1000) })));

    static readonly ValidationRequest = Schema.Struct({
        'webhook-request-origin': Schema.optional(Schema.String),
        'webhook-request-rate': Schema.optional(HttpBinding.RequestRate.pipe(Schema.catchDecoding(() => Effect.succeedNone))),
        'webhook-request-callback': Schema.optional(Schema.String),
    });

    static readonly ValidationResponse = Schema.Struct({ 'webhook-allowed-origin': Schema.optional(Schema.String), 'webhook-allowed-rate': Schema.optional(HttpBinding.AllowedRate) });

    static readonly decodeOptions = <S extends Schema.Top>(schema: S) => {
        const decode = Schema.decodeEffect(schema);
        return (options: S['Encoded']): Effect.Effect<S['Type'], Cause.IllegalArgumentError, S['DecodingServices']> => decode(options).pipe(Effect.mapError(({ message }) => new Cause.IllegalArgumentError(message)));
    };

    static readonly rejectStale = (now: DateTime.Utc, tolerance: Duration.Duration, subject: string) => (timestamp: Option.Option<DateTime.Utc>) =>
        timestamp.pipe(
            Option.map(DateTime.distance(now)),
            Option.map(Duration.abs),
            Option.filter(Duration.isGreaterThan(tolerance)),
            Option.map((skew) => HttpSecurityError.of({ _tag: 'Stale', skew }, subject)),
            Effect.transposeOption,
        );

    static readonly bodyOf = (request: HttpClientRequest.HttpClientRequest) =>
        Match.value(request.body).pipe(
            Match.tag('Uint8Array', ({ body }) => Effect.succeed(body)),
            Match.tag('Empty', () => Effect.succeed(new Uint8Array())),
            Match.orElse(({ _tag }) => Effect.fail(new Cause.IllegalArgumentError(`body: ${_tag} body holds no bytes to sign`))),
        );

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
