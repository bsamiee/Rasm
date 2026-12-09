import { ReasonError } from '@rasm/errors/reason';
import { Array, DateTime, Duration, Effect, ErrorReporter, type LogLevel, Option, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class HttpSecurityError extends Schema.TaggedError<HttpSecurityError, { readonly brand: unique symbol }>()(
    'HttpSecurityError',
    ReasonError.fields({
        Protocol: { protocol: Schema.String },
        Credentials: {},
        Port: { port: Schema.Int },
        Host: { host: Schema.String },
        Address: { address: Schema.String },
        Redirect: { location: Schema.String },
        Unsigned: {},
        Mismatch: {},
        Stale: { skew: Schema.Duration },
        Origin: { origin: Schema.optionalKey(Schema.String), site: Schema.optionalKey(Schema.String) },
        Authority: { authority: Schema.optionalKey(Schema.String) },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: HttpSecurityError['reason'], subject: string, cause?: unknown) => HttpSecurityError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: HttpSecurityError['reason'], subject: string) => (cause?: unknown) => HttpSecurityError.of(reason, subject, cause);

    // --- [FRESHNESS]

    static readonly rejectStale = (subject: string, tolerance: Duration.Duration, { issued, expires = Option.none() }: { readonly issued: Option.Option<DateTime.Utc>; readonly expires?: Option.Option<DateTime.Utc> }) =>
        Effect.flatMap(DateTime.now, (now) =>
            Array.findFirst([...Option.toArray(issued).map((at) => at.pipe(DateTime.distance(now), Duration.abs)), ...Option.toArray(expires).map(DateTime.distance(now))], Duration.isGreaterThan(tolerance)).pipe(
                Option.map((skew) => HttpSecurityError.of({ _tag: 'Stale', skew }, subject)),
                Effect.transposeOption,
                Effect.asVoid,
            ),
        );

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return HttpSecurityError.fields.reason.isAnyOf(['Unsigned', 'Mismatch', 'Stale'])(this.reason) ? 'Info' : 'Warn';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpSecurityError };
