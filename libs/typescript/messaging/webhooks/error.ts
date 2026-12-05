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
            BlockedDestination: { url: Schema.String, detail: Schema.String },
            DisallowedOrigin: { origin: Schema.OptionFromOptionalKey(Schema.String) },
        }),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [RESPONSES]

    static readonly #byReason = Record.map(
        {
            Unsigned: { status: 'Unauthorized', severity: 'Info' },
            Mismatch: { status: 'Unauthorized', severity: 'Info' },
            Stale: { status: 'Unauthorized', severity: 'Info' },
            UnsupportedMediaType: { status: 'UnsupportedMediaType', severity: 'Info' },
            BlockedDestination: { status: 'Forbidden', severity: 'Warn' },
            DisallowedOrigin: { status: 'Forbidden', severity: 'Warn' },
        } as const satisfies Record<WebhookError['reason']['_tag'], { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>,
        ({ status, severity }) => ({ response: ProblemDetails.toResponse({ type: ProblemDetails.blankType, status: HttpStatus.fromLiteral(status), title: String.noCase(status, { transform: String.capitalize }) }), severity }),
    );

    // --- [CONSTRUCTORS]

    static readonly of = (reason: WebhookError['reason'], subject: string) => (cause?: unknown) => {
        const parts = WebhookError.fields.reason.matchOrElse(
            reason,
            {
                Stale: ({ skew }) => [Duration.format(skew)],
                UnsupportedMediaType: ({ received, expected }) => Record.collect({ received, expected: Option.some(expected) }, (key, value) => Option.toArray(value).flatMap((text) => (String.hasNonWhitespace(text) ? [`${key} ${String.trim(text)}`] : []))).flat(),
                BlockedDestination: ({ url, detail }) => [url, detail],
                DisallowedOrigin: ({ origin }) => Option.toArray(origin),
            },
            Array.empty<string>,
        );
        const details = parts.map(String.trim).filter(String.isNonEmpty).join(', ');
        const summary = `${subject}: ${String.noCase(reason._tag)}`;
        return WebhookError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: String.isNonEmpty(details) ? `${summary} (${details})` : summary });
    };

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

    get status() {
        return WebhookError.#byReason[this.reason._tag].response.status;
    }

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(WebhookError.#byReason[this.reason._tag].response);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebhookError };
