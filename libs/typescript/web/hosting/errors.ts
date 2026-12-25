import { ReasonError } from '@rasm/errors/reason';
import { problemResponse } from '@rasm/http/message/problem-response';
import { Duration, Effect, Schema } from 'effect';
import { HttpServerRespondable, HttpServerResponse, type HttpStatus } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

class HostingError extends ReasonError.tagged<HostingError>()(
    'HostingError',
    { Unavailable: { status: Schema.optionalKey(Schema.Int) }, Unconfigured: {}, Missing: {}, Invalid: {}, Unsupported: { fields: Schema.NonEmptyArray(Schema.String) }, RateLimited: { retryAfter: Schema.Duration } },
    { severity: { Missing: 'Warn', Invalid: 'Warn', Unsupported: 'Warn', RateLimited: 'Info' } },
) {
    static readonly #statuses = { Unavailable: 'ServiceUnavailable', Unconfigured: 'ServiceUnavailable', Missing: 'InternalServerError', Invalid: 'InternalServerError', Unsupported: 'InternalServerError', RateLimited: 'TooManyRequests' } as const satisfies Record<HostingError['reason']['_tag'], HttpStatus.Literal>;

    [HttpServerRespondable.symbol]() {
        const response = problemResponse(HostingError.#statuses[this.reason._tag]);
        return Effect.succeed(this.reason._tag === 'RateLimited' ? HttpServerResponse.setHeader(response, 'retry-after', `${Math.ceil(Duration.toSeconds(this.reason.retryAfter))}`) : response);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostingError };
