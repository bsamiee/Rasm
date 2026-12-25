import { ReasonError } from '@rasm/errors/reason';
import { problemResponse } from '@rasm/http/message/problem-response';
import { Effect, Schema } from 'effect';
import { HttpServerRespondable } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

class WebhookError extends ReasonError.tagged<WebhookError>()(
    'WebhookError',
    { UnsupportedMediaType: { contentType: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.String }, DisallowedOrigin: { origin: Schema.OptionFromOptionalKey(Schema.String) }, DisallowedRate: {}, DisallowedCallback: { callback: Schema.String }, DisallowedMethod: { allow: Schema.Array(Schema.String) } },
    { severity: { UnsupportedMediaType: 'Info', DisallowedOrigin: 'Warn', DisallowedRate: 'Warn', DisallowedCallback: 'Warn', DisallowedMethod: 'Warn' } },
) {
    [HttpServerRespondable.symbol]() {
        return Effect.succeed(problemResponse(this.reason._tag === 'UnsupportedMediaType' ? 'UnsupportedMediaType' : 'Forbidden', { detail: this.message }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebhookError };
