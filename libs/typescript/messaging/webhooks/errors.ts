import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class WebhookError extends Schema.TaggedError<WebhookError, { readonly brand: unique symbol }>()(
    'WebhookError',
    ReasonError.fields({
        UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.String },
        DisallowedOrigin: { origin: Schema.OptionFromOptionalKey(Schema.String) },
        DisallowedRate: {},
        DisallowedCallback: { callback: Schema.String },
        DisallowedMethod: { allow: Schema.Array(Schema.String) },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: WebhookError['reason'], subject: string, cause?: unknown) => WebhookError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: WebhookError['reason'], subject: string) => (cause?: unknown) => WebhookError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'UnsupportedMediaType' ? 'Info' : 'Warn';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebhookError };
