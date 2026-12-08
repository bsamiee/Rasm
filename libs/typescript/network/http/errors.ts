import { Array, DateTime, Duration, Effect, ErrorReporter, type LogLevel, Option, Record, Schema, String, Struct } from 'effect';
import { HttpServerRespondable, type HttpStatus } from 'effect/http';
import { Problem } from '#/problem';

// --- [ERRORS] --------------------------------------------------------------------------

class HttpSecurityError
    extends Schema.TaggedError<HttpSecurityError, { readonly brand: unique symbol }>()('HttpSecurityError', {
        reason: Schema.TaggedUnion({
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
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [CONSTRUCTORS]

    static readonly of = (reason: HttpSecurityError['reason'], subject: string, cause?: unknown) => HttpSecurityError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, 'refused', String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });

    // --- [FRESHNESS]

    static readonly rejectStale = (subject: string, tolerance: Duration.Duration, { issued, expires = Option.none() }: { readonly issued: Option.Option<DateTime.Utc>; readonly expires?: Option.Option<DateTime.Utc> }) =>
        Effect.flatMap(DateTime.now, (now) =>
            Array.findFirst([...Option.toArray(issued).map((at) => at.pipe(DateTime.distance(now), Duration.abs)), ...Option.toArray(expires).map(DateTime.distance(now))], Duration.isGreaterThan(tolerance)).pipe(
                Option.map((skew) => HttpSecurityError.of({ _tag: 'Stale', skew }, subject)),
                Effect.transposeOption,
            ),
        );

    // --- [REPORTING]

    static readonly #responses = {
        Protocol: { status: 'UnprocessableEntity', severity: 'Warn' },
        Credentials: { status: 'UnprocessableEntity', severity: 'Warn' },
        Port: { status: 'UnprocessableEntity', severity: 'Warn' },
        Host: { status: 'UnprocessableEntity', severity: 'Warn' },
        Address: { status: 'UnprocessableEntity', severity: 'Warn' },
        Redirect: { status: 'BadGateway', severity: 'Warn' },
        Unsigned: { status: 'Unauthorized', severity: 'Info' },
        Mismatch: { status: 'Unauthorized', severity: 'Info' },
        Stale: { status: 'Unauthorized', severity: 'Info' },
        Origin: { status: 'Forbidden', severity: 'Warn' },
        Authority: { status: 'Forbidden', severity: 'Warn' },
    } as const satisfies Record<HttpSecurityError['reason']['_tag'], { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>;

    override get [ErrorReporter.severity]() {
        return HttpSecurityError.#responses[this.reason._tag].severity;
    }

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag, subject: this.subject };
    }

    // --- [HTTP]

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(Problem.blank(HttpSecurityError.#responses[this.reason._tag].status));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpSecurityError };
