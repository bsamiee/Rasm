import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class WebhookError extends ReasonError.tagged<WebhookError>()('WebhookError', {
    UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.String },
    DisallowedOrigin: { origin: Schema.OptionFromOptionalKey(Schema.String) },
    DisallowedRate: {},
    DisallowedCallback: { callback: Schema.String },
    DisallowedMethod: { allow: Schema.Array(Schema.String) },
}) {
    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'UnsupportedMediaType' ? 'Info' : 'Warn';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebhookError };
