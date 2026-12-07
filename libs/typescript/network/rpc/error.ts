import { Array, Duration, Effect, ErrorReporter, Function, Option, pipe, Record, Schema, String } from 'effect';
import { Headers, HttpServerRespondable, HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';
import type { OpenRpc } from 'effect/rpc';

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
    // --- [DESCRIPTORS]

    static readonly #byReason = Record.map(
        {
            Unauthorized: { code: -32_001, status: 'Unauthorized' },
            Forbidden: { code: -32_003, status: 'Forbidden' },
            NotFound: { code: -32_004, status: 'NotFound' },
            InvalidArgument: { code: -32_602, status: 'BadRequest' },
            DeadlineExceeded: { code: -32_054, status: 'GatewayTimeout' },
            RateLimited: { code: -32_029, status: 'TooManyRequests' },
            Unavailable: { code: -32_053, status: 'ServiceUnavailable' },
        } as const satisfies Record<RpcError['reason']['_tag'], { readonly code: number; readonly status: HttpStatus.Literal }>,
        ({ code, status }) => ({
            code,
            response: ProblemDetails.toResponse({
                type: ProblemDetails.blankType,
                status: HttpStatus.fromLiteral(status),
                title: String.noCase(status, { transform: String.capitalize }),
            }),
        }),
    );

    static readonly openRpcErrors: readonly OpenRpc.OpenRPCError[] = Record.collect(RpcError.#byReason, (tag, { code }) => ({
        code,
        message: String.noCase(tag, { transform: String.capitalize }),
    }));

    // --- [CONSTRUCTORS]

    static readonly of = (reason: RpcError['reason'], subject: string): RpcError => {
        const parts = RpcError.fields.reason.match(reason, {
            Unauthorized: ({ detail }) => Array.fromNullishOr(detail),
            Forbidden: ({ detail }) => Array.fromNullishOr(detail),
            NotFound: ({ resource }) => Array.fromNullishOr(resource),
            InvalidArgument: ({ detail }) => [detail],
            DeadlineExceeded: ({ duration }) => [Duration.format(duration)],
            RateLimited: ({ retryAfter }) => [`retry after ${Duration.format(retryAfter)}`],
            Unavailable: ({ detail, retryAfter }) => [...Array.fromNullishOr(detail), ...Array.fromNullishOr(retryAfter).map((value) => `retry after ${Duration.format(value)}`)],
        });
        return RpcError.make({
            reason,
            code: RpcError.#byReason[reason._tag].code,
            subject,
            message: [subject, String.noCase(reason._tag), ...parts].map(String.trim).filter(String.isNonEmpty).join(' '),
        });
    };

    // --- [REPORTING]

    override get [ErrorReporter.ignore](): boolean {
        return this.status < 500;
    }

    override get [ErrorReporter.severity](): 'Error' | 'Warn' {
        return this.status >= 500 ? 'Error' : 'Warn';
    }

    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return { reason: this.reason._tag, subject: this.subject, code: this.code };
    }

    // --- [HTTP]

    get status(): number {
        return RpcError.#byReason[this.reason._tag].response.status;
    }

    [HttpServerRespondable.symbol](): Effect.Effect<HttpServerResponse.HttpServerResponse> {
        const base = RpcError.#byReason[this.reason._tag].response;
        const delay = RpcError.fields.reason.matchOrElse(
            this.reason,
            {
                RateLimited: ({ retryAfter }) => retryAfter,
                Unavailable: ({ retryAfter }) => retryAfter,
            },
            Function.constUndefined,
        );
        return Effect.succeed(
            Option.fromUndefinedOr(delay).pipe(
                Option.filter(Duration.isFinite),
                Option.match({
                    onNone: () => base,
                    onSome: (finite) => HttpServerResponse.setHeader(base, 'retry-after', pipe(finite, Headers.retryAfterDuration, Headers.formatRetryAfter)),
                }),
            ),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RpcError };
