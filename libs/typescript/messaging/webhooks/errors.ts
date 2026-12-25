import { ReasonError } from '@rasm/errors/reason';
import { problem } from '@rasm/http/message/problem';
import { Effect, ErrorReporter, type LogLevel, Schema } from 'effect';
import { HttpServerRespondable } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

class WebhookError extends ReasonError.tagged<WebhookError>()('WebhookError', {
    UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.String },
    DisallowedOrigin: { origin: Schema.OptionFromOptionalKey(Schema.String) },
    DisallowedRate: {},
    DisallowedCallback: { callback: Schema.String },
    DisallowedMethod: { allow: Schema.Array(Schema.String) },
}) {
    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'UnsupportedMediaType' ? 'Info' : 'Warn';
    }

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(problem(this.reason._tag === 'UnsupportedMediaType' ? 'UnsupportedMediaType' : 'Forbidden', { detail: this.message }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebhookError };
