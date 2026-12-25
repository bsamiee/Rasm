import { ReasonError } from '@rasm/errors/reason';
import { problemResponse } from '@rasm/http/message/problem-response';
import { Effect, ErrorReporter, Schema } from 'effect';
import { HttpServerRespondable, type HttpStatus } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

class HostingError extends ReasonError.tagged<HostingError>()(
    'HostingError',
    { Unavailable: { status: Schema.optionalKey(Schema.Int) }, Unconfigured: {}, Missing: {}, Invalid: {}, Unsupported: { fields: Schema.NonEmptyArray(Schema.String) }, RateLimited: {} },
    { severity: { Missing: 'Warn', Invalid: 'Warn', Unsupported: 'Warn', RateLimited: 'Warn' } },
) {
    static readonly #statuses = { Unavailable: 'ServiceUnavailable', Unconfigured: 'ServiceUnavailable', Missing: 'InternalServerError', Invalid: 'InternalServerError', Unsupported: 'InternalServerError', RateLimited: 'TooManyRequests' } as const satisfies Record<HostingError['reason']['_tag'], HttpStatus.Literal>;

    override get [ErrorReporter.ignore](): boolean {
        return this.reason._tag === 'RateLimited';
    }

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(problemResponse(HostingError.#statuses[this.reason._tag]));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostingError };
