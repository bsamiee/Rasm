import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Record, Schema, String } from 'effect';
import { HttpStatus } from 'effect/http';
import type { OpenRpc } from 'effect/rpc';

// --- [ERRORS] --------------------------------------------------------------------------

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
    // --- [DESCRIPTORS]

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

    // --- [CONSTRUCTORS]

    static readonly of = (reason: RpcError['reason'], subject: string): RpcError => RpcError.make({ reason, subject, message: ReasonError.format(reason, subject), code: RpcError.#byReason[reason._tag].code });

    static readonly from = (reason: RpcError['reason'], subject: string) => () => RpcError.of(reason, subject);

    // --- [REPORTING]

    override get [ErrorReporter.ignore](): boolean {
        return HttpStatus.fromLiteral(this.status) < 500;
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this[ErrorReporter.ignore] ? 'Warn' : 'Error';
    }

    override get [ErrorReporter.attributes]() {
        return { ...ReasonError.attributes(this), code: this.code };
    }

    // --- [HTTP]

    get status(): HttpStatus.Literal {
        return RpcError.#byReason[this.reason._tag].status;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RpcError };
