import { Array, Duration, Effect, ErrorReporter, type LogLevel, Option, pipe, Record, Schema, String } from 'effect';
import { HttpServerRespondable, type HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class WebhookError
    extends Schema.TaggedError<WebhookError, { readonly brand: unique symbol }>()('WebhookError', {
        reason: Schema.TaggedUnion({
            Unsigned: {},
            Mismatch: {},
            Stale: { skew: Schema.Duration },
            UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.String },
            BlockedDestination: { url: Schema.String, detail: Schema.String },
        }),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    static readonly of = (reason: WebhookError['reason'], subject: string) => {
        const details = WebhookError.fields.reason.matchOrElse(
            reason,
            {
                Stale: ({ skew }) => [Duration.format(skew)],
                UnsupportedMediaType: ({ received, expected }) => [
                    pipe(
                        { received, expected: Option.some(expected) },
                        Record.getSomes,
                        Record.map(String.trim),
                        Record.filter(String.isNonEmpty),
                        Record.collect((label, value) => `${label} ${value}`),
                        Array.join(', '),
                    ),
                ],
                BlockedDestination: ({ url, detail }) => [url, detail],
            },
            Array.empty<string>,
        );
        const message = [subject, String.noCase(reason._tag), ...details].filter(String.isNonEmpty).join(' ');
        return (cause?: unknown) => WebhookError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message });
    };

    get status(): number {
        return responses[this.reason._tag].status;
    }

    override get [ErrorReporter.ignore](): boolean {
        return this.reason._tag !== 'BlockedDestination';
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'BlockedDestination' ? 'Warn' : 'Info';
    }

    [HttpServerRespondable.symbol](): Effect.Effect<HttpServerResponse.HttpServerResponse> {
        return Effect.succeed(responses[this.reason._tag]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const responses = Record.map(
    {
        Unsigned: 'Unauthorized',
        Mismatch: 'Unauthorized',
        Stale: 'Unauthorized',
        UnsupportedMediaType: 'UnsupportedMediaType',
        BlockedDestination: 'Forbidden',
    } as const satisfies Record<WebhookError['reason']['_tag'], HttpStatus.Literal>,
    (literal) => ProblemDetails.toResponse({ type: ProblemDetails.blankType, status: HttpStatus.fromLiteral(literal), title: String.noCase(literal, { transform: String.capitalize }) }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebhookError };
