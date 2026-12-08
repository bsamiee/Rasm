import { Effect, ErrorReporter, type LogLevel, Option, Record, Schema, String, Struct } from 'effect';
import { HttpServerRespondable, HttpStatus, ProblemDetails } from 'effect/http';
import { message } from 'statuses';

// --- [ERRORS] --------------------------------------------------------------------------

class HostingError
    extends Schema.TaggedError<HostingError, { readonly brand: unique symbol }>()('HostingError', {
        reason: Schema.TaggedUnion({
            Unavailable: { status: Schema.optionalKey(Schema.Int) },
            Unconfigured: {},
            Invalid: {},
            Unsupported: { fields: Schema.NonEmptyArray(Schema.String) },
            Failed: {},
        }),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [CONSTRUCTORS]

    static readonly of = (reason: HostingError['reason'], subject: string) => (cause?: unknown) => HostingError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.noCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag'])).flat()].join(' ') });

    // --- [REPORTING]

    static readonly #responses = {
        Unavailable: { status: 'ServiceUnavailable', severity: 'Warn' },
        Unconfigured: { status: 'ServiceUnavailable', severity: 'Error' },
        Invalid: { status: 'InternalServerError', severity: 'Error' },
        Unsupported: { status: 'InternalServerError', severity: 'Error' },
        Failed: { status: 'InternalServerError', severity: 'Error' },
    } as const satisfies Record<HostingError['reason']['_tag'], { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>;

    override get [ErrorReporter.severity]() {
        return HostingError.#responses[this.reason._tag].severity;
    }

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag, subject: this.subject };
    }

    // --- [HTTP]

    [HttpServerRespondable.symbol]() {
        const { status } = HostingError.#responses[this.reason._tag];
        return Effect.succeed(
            ProblemDetails.toResponse({
                type: ProblemDetails.blankType,
                status: HttpStatus.fromLiteral(status),
                ...Option.fromUndefinedOr(message[HttpStatus.fromLiteral(status)]).pipe(
                    Option.map((title) => ({ title })),
                    Option.getOrUndefined,
                ),
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostingError };
