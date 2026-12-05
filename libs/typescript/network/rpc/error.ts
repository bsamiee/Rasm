import { Array, Duration, Effect, ErrorReporter, Function, pipe, Record, Schema, String } from 'effect';
import { Headers, HttpServerRespondable, HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';
import type { OpenRpc } from 'effect/rpc';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPEC = {
    Unauthorized: { code: -32_001, status: 'Unauthorized' },
    Forbidden: { code: -32_003, status: 'Forbidden' },
    NotFound: { code: -32_004, status: 'NotFound' },
    InvalidArgument: { code: -32_602, status: 'BadRequest' },
    DeadlineExceeded: { code: -32_054, status: 'GatewayTimeout' },
    RateLimited: { code: -32_029, status: 'TooManyRequests' },
    Unavailable: { code: -32_053, status: 'ServiceUnavailable' },
} as const satisfies Record<RpcError['reason']['_tag'], { readonly code: number; readonly status: HttpStatus.Literal }>;

const RESPONSES: Readonly<Record<RpcError['reason']['_tag'], HttpServerResponse.HttpServerResponse>> = Record.map(SPEC, ({ status }) =>
    ProblemDetails.toResponse({
        type: ProblemDetails.blankType,
        status: HttpStatus.fromLiteral(status),
        title: String.noCase(status, { transform: String.capitalize }),
    }),
);

// --- [ERRORS] --------------------------------------------------------------------------

class RpcError
    extends Schema.TaggedError<RpcError, { readonly brand: unique symbol }>()('RpcError', {
        reason: Schema.TaggedUnion({
            Unauthorized: { detail: Schema.optionalKey(Schema.String) },
            Forbidden: { detail: Schema.optionalKey(Schema.String) },
            NotFound: { resource: Schema.optionalKey(Schema.String) },
            InvalidArgument: { detail: Schema.String },
            DeadlineExceeded: { duration: Schema.Duration },
            RateLimited: { retryAfter: Schema.Duration },
            Unavailable: { detail: Schema.optionalKey(Schema.String), retryAfter: Schema.optionalKey(Schema.Duration) },
        }),
        code: Schema.Int,
        subject: Schema.String,
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    static readonly of = (reason: RpcError['reason'], subject: string) => () =>
        RpcError.make({
            reason,
            code: SPEC[reason._tag].code,
            subject,
            message: [subject, String.noCase(reason._tag), ...formatReason(reason)].map(String.trim).filter(String.isNonEmpty).join(' '),
        });

    static readonly openRpcErrors: readonly OpenRpc.OpenRPCError[] = Record.collect(SPEC, (tag, { code }) => ({
        code,
        message: String.noCase(tag, { transform: String.capitalize }),
    }));

    get status(): number {
        return RESPONSES[this.reason._tag].status;
    }

    override get [ErrorReporter.ignore](): boolean {
        return this.status < 500;
    }

    override get [ErrorReporter.severity](): 'Error' | 'Warn' {
        return this.status >= 500 ? 'Error' : 'Warn';
    }

    [HttpServerRespondable.symbol](): Effect.Effect<HttpServerResponse.HttpServerResponse> {
        const base = RESPONSES[this.reason._tag];
        const delay = retryDelay(this.reason);
        return Effect.succeed(delay !== undefined && Duration.isFinite(delay) ? HttpServerResponse.setHeader(base, 'retry-after', pipe(delay, Headers.retryAfterDuration, Headers.formatRetryAfter)) : base);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatRetry = (value: Duration.Duration) => `retry after ${Duration.format(value)}`;

const formatReason = RpcError.fields.reason.match({
    Unauthorized: ({ detail }) => Array.fromNullishOr(detail),
    Forbidden: ({ detail }) => Array.fromNullishOr(detail),
    NotFound: ({ resource }) => Array.fromNullishOr(resource),
    InvalidArgument: ({ detail }) => [detail],
    DeadlineExceeded: ({ duration }) => [Duration.format(duration)],
    RateLimited: ({ retryAfter }) => [formatRetry(retryAfter)],
    Unavailable: ({ detail, retryAfter }) => [...Array.fromNullishOr(detail), ...Array.fromNullishOr(retryAfter).map(formatRetry)],
});

const retryDelay = RpcError.fields.reason.matchOrElse(
    {
        RateLimited: ({ retryAfter }) => retryAfter,
        Unavailable: ({ retryAfter }) => retryAfter,
    },
    Function.constUndefined,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { RpcError };
