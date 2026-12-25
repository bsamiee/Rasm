import { ReasonError } from '@rasm/errors/reason';
import { problemResponse } from '@rasm/http/message/problem-response';
import { Effect, Schema } from 'effect';
import { HttpServerRespondable, type HttpStatus } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

class CloudEventError extends ReasonError.tagged<CloudEventError>()(
    'CloudEventError',
    { Malformed: {}, UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.Array(Schema.String) }, UnknownEventType: {}, PayloadTooLarge: { size: Schema.OptionFromOptionalKey(Schema.ByteSize), limit: Schema.ByteSize } },
    { severity: { Malformed: 'Info', UnsupportedMediaType: 'Info', UnknownEventType: 'Info', PayloadTooLarge: 'Warn' } },
) {
    static readonly #statuses = { Malformed: 'BadRequest', UnsupportedMediaType: 'UnsupportedMediaType', UnknownEventType: 'BadRequest', PayloadTooLarge: 'PayloadTooLarge' } as const satisfies Record<CloudEventError['reason']['_tag'], HttpStatus.Literal>;

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(problemResponse(CloudEventError.#statuses[this.reason._tag], { detail: this.message }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEventError };
