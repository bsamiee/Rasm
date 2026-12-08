import { STATUS_CODES } from 'node:http';
import { Effect, ErrorReporter, type LogLevel, Option, Record, Schema, String, Struct } from 'effect';
import { HttpServerRespondable, HttpStatus, ProblemDetails } from 'effect/http';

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
            Origin: { origin: Schema.String },
            Authority: { authority: Schema.String },
        }),
        subject: Schema.String,
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [CONSTRUCTORS]

    static readonly of = (reason: HttpSecurityError['reason'], subject: string) => HttpSecurityError.make({ reason, subject, message: [subject, 'refused', String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });

    // --- [REPORTING]

    static readonly #statuses = {
        Protocol: 'UnprocessableEntity',
        Credentials: 'UnprocessableEntity',
        Port: 'UnprocessableEntity',
        Host: 'UnprocessableEntity',
        Address: 'UnprocessableEntity',
        Redirect: 'BadGateway',
        Unsigned: 'Unauthorized',
        Mismatch: 'Unauthorized',
        Stale: 'Unauthorized',
        Origin: 'Forbidden',
        Authority: 'Forbidden',
    } as const satisfies Record<HttpSecurityError['reason']['_tag'], HttpStatus.Literal>;

    override readonly [ErrorReporter.severity]: LogLevel.Severity = 'Warn';

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag, subject: this.subject };
    }

    // --- [HTTP]

    [HttpServerRespondable.symbol]() {
        const status = HttpStatus.fromLiteral(HttpSecurityError.#statuses[this.reason._tag]);
        return Effect.succeed(
            ProblemDetails.toResponse({
                type: ProblemDetails.blankType,
                status,
                ...Option.fromUndefinedOr(STATUS_CODES[status]).pipe(
                    Option.map((title) => ({ title })),
                    Option.getOrUndefined,
                ),
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpSecurityError };
