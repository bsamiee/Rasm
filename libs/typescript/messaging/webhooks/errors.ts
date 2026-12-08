import { Array, Duration, Effect, ErrorReporter, type LogLevel, Option, Record, Schema, String } from 'effect';
import { HttpServerRespondable, HttpStatus, ProblemDetails } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class WebhookError
    extends Schema.TaggedError<WebhookError, { readonly brand: unique symbol }>()('WebhookError', {
        reason: Schema.TaggedUnion({
            Unsigned: {},
            Mismatch: {},
            Stale: { skew: Schema.Duration },
            UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.String },
            DisallowedOrigin: { origin: Schema.OptionFromOptionalKey(Schema.String) },
            DisallowedRate: { rate: Schema.OptionFromOptionalKey(Schema.String) },
            DisallowedCallback: { callback: Schema.String },
        }),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [CONSTRUCTORS]

    static readonly of = (reason: WebhookError['reason'], subject: string) => (cause?: unknown) => {
        const details = WebhookError.fields.reason
            .matchOrElse(
                reason,
                {
                    Stale: ({ skew }) => [Duration.format(skew)],
                    UnsupportedMediaType: ({ received, expected }) => {
                        const actual = received.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty), Option.getOrUndefined);
                        const wanted = String.trim(expected);
                        return [...(actual === undefined ? [] : [`received ${actual}`]), ...(String.isNonEmpty(wanted) ? [`expected ${wanted}`] : [])];
                    },
                    DisallowedOrigin: ({ origin }) => origin.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty), Option.toArray),
                    DisallowedRate: ({ rate }) => rate.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty), Option.toArray),
                    DisallowedCallback: ({ callback }) => [callback],
                },
                Array.empty<string>,
            )
            .join(', ');
        const summary = `${subject}: ${String.noCase(reason._tag)}`;
        return WebhookError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: String.isNonEmpty(details) ? `${summary} (${details})` : summary });
    };

    // --- [SPEC]

    static readonly #byReason = Record.map(
        {
            Unsigned: { status: 'Unauthorized', severity: 'Info' },
            Mismatch: { status: 'Unauthorized', severity: 'Info' },
            Stale: { status: 'Unauthorized', severity: 'Info' },
            UnsupportedMediaType: { status: 'UnsupportedMediaType', severity: 'Info' },
            DisallowedOrigin: { status: 'Forbidden', severity: 'Warn' },
            DisallowedRate: { status: 'Forbidden', severity: 'Warn' },
            DisallowedCallback: { status: 'Forbidden', severity: 'Warn' },
        } as const satisfies Record<WebhookError['reason']['_tag'], { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>,
        ({ status, severity }) => ({ response: Effect.succeed(ProblemDetails.toResponse({ type: ProblemDetails.blankType, status: HttpStatus.fromLiteral(status), title: String.noCase(status, { transform: String.capitalize }) })), severity }),
    );

    // --- [REPORTING]

    override get [ErrorReporter.ignore]() {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.severity]() {
        return WebhookError.#byReason[this.reason._tag].severity;
    }

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag, subject: this.subject };
    }

    // --- [HTTP]

    [HttpServerRespondable.symbol]() {
        return WebhookError.#byReason[this.reason._tag].response;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebhookError };
