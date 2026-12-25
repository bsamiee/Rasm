import { ReasonError } from '@rasm/errors/reason';
import { problem } from '@rasm/http/message/problem';
import { Effect, ErrorReporter, type LogLevel, Schema } from 'effect';
import { HttpServerRespondable, type HttpStatus } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

class CloudEventError extends ReasonError.tagged<CloudEventError>()('CloudEventError', {
    Malformed: {},
    UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.Array(Schema.String) },
    UnknownEventType: {},
    PayloadTooLarge: { size: Schema.OptionFromOptionalKey(Schema.ByteSize), limit: Schema.ByteSize },
}) {
    static readonly #statuses = { Malformed: 'BadRequest', UnsupportedMediaType: 'UnsupportedMediaType', UnknownEventType: 'BadRequest', PayloadTooLarge: 'PayloadTooLarge' } as const satisfies Record<CloudEventError['reason']['_tag'], HttpStatus.Literal>;

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'PayloadTooLarge' ? 'Warn' : 'Info';
    }

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(problem(CloudEventError.#statuses[this.reason._tag], { detail: this.message }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEventError };
