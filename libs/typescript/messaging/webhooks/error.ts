import { Duration, Effect, ErrorReporter, Schema, String } from 'effect';
import { HttpServerRespondable, HttpServerResponse, HttpStatus } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class WebhookError extends Schema.TaggedError<WebhookError, { readonly brand: unique symbol }>()('WebhookError', {
    reason: Schema.TaggedUnion({
        Unsigned: {},
        Mismatch: {},
        Stale: { skew: Schema.Duration },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: WebhookError['reason'], subject: string) => (cause?: unknown) => {
        const detail = WebhookError.fields.reason.matchOrElse(reason, { Stale: ({ skew }) => [Duration.format(skew)] }, () => []);
        return WebhookError.make({
            reason,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [subject, String.toLowerCase(reason._tag), ...detail].join(' '),
        });
    };
    override readonly [ErrorReporter.ignore] = true;

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(HttpServerResponse.text(this.message, { status: HttpStatus.fromLiteral('Unauthorized') }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebhookError };
