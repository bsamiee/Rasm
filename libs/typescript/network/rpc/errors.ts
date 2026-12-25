import { ReasonError } from '@rasm/errors/reason';
import { problem } from '@rasm/http/message/problem';
import { Duration, Effect, ErrorReporter, type LogLevel, Record, Schema, String } from 'effect';
import { Headers, HttpServerRespondable, HttpServerResponse, HttpStatus } from 'effect/http';
import type { OpenRpc } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

class RpcError extends Schema.TaggedError<RpcError, { readonly brand: unique symbol }>()('RpcError', {
    reason: Schema.TaggedUnion({
        Unauthorized: { detail: Schema.optionalKey(Schema.String) },
        Forbidden: { detail: Schema.optionalKey(Schema.String) },
        NotFound: { resource: Schema.optionalKey(Schema.String) },
        InvalidArgument: { detail: Schema.String },
        DeadlineExceeded: { duration: Schema.Duration },
        RateLimited: { retryAfter: Schema.Duration },
        Unavailable: { detail: Schema.optionalKey(Schema.String), retryAfter: Schema.optionalKey(Schema.Duration) },
    }),
    subject: Schema.String,
    message: Schema.String,
    code: Schema.Int,
}) {
    static readonly #byReason = {
        Unauthorized: { code: -32_001, status: 'Unauthorized' },
        Forbidden: { code: -32_003, status: 'Forbidden' },
        NotFound: { code: -32_004, status: 'NotFound' },
        InvalidArgument: { code: -32_602, status: 'BadRequest' },
        DeadlineExceeded: { code: -32_054, status: 'GatewayTimeout' },
        RateLimited: { code: -32_029, status: 'TooManyRequests' },
        Unavailable: { code: -32_053, status: 'ServiceUnavailable' },
    } as const satisfies Record<RpcError['reason']['_tag'], { readonly code: number; readonly status: HttpStatus.Literal }>;

    static readonly openRpcErrors: readonly OpenRpc.OpenRPCError[] = Record.collect(RpcError.#byReason, (tag, { code }) => ({ code, message: String.noCase(tag, { transform: String.capitalize }) }));

    static readonly of = (reason: RpcError['reason'], subject: string): RpcError => RpcError.make({ reason, subject, message: ReasonError.format(reason, subject), code: RpcError.#byReason[reason._tag].code });

    static readonly from = (reason: RpcError['reason'], subject: string) => () => RpcError.of(reason, subject);

    override get [ErrorReporter.ignore](): boolean {
        return HttpStatus.fromLiteral(this.status) < 500;
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this[ErrorReporter.ignore] ? 'Warn' : 'Error';
    }

    override get [ErrorReporter.attributes]() {
        return { ...ReasonError.attributes(this), code: this.code };
    }

    get status(): HttpStatus.Literal {
        return RpcError.#byReason[this.reason._tag].status;
    }

    [HttpServerRespondable.symbol]() {
        const { detail, retryAfter } = { detail: undefined, retryAfter: undefined, ...this.reason };
        const response = problem(this.status, detail === undefined ? {} : { detail });
        return Effect.succeed(retryAfter !== undefined && Duration.isFinite(retryAfter) ? HttpServerResponse.setHeader(response, 'retry-after', retryAfter.pipe(Headers.retryAfterDuration, Headers.formatRetryAfter)) : response);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RpcError };
