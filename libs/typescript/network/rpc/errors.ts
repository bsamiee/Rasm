import { ReasonError } from '@rasm/errors/reason';
import { problemResponse } from '@rasm/http/message/problem-response';
import { Duration, Effect, type Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Headers, HttpServerRespondable, HttpServerResponse, type HttpStatus } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

class RpcError extends ReasonError.tagged<RpcError>()(
    'RpcError',
    {
        Unauthorized: { detail: Schema.optionalKey(Schema.String) },
        Forbidden: { detail: Schema.optionalKey(Schema.String) },
        NotFound: { resource: Schema.optionalKey(Schema.String) },
        InvalidArgument: { detail: Schema.String },
        DeadlineExceeded: { duration: Schema.Duration },
        RateLimited: { retryAfter: Schema.Duration },
        Unavailable: { detail: Schema.optionalKey(Schema.String), retryAfter: Schema.optionalKey(Schema.Duration) },
    },
    { severity: { Unauthorized: 'Info', Forbidden: 'Info', NotFound: 'Info', InvalidArgument: 'Info', RateLimited: 'Info' }, fields: { cause: Schema.optionalKey(Schema.Unknown).pipe(Schema.decodeTo(Schema.optionalKey(Schema.Unknown), { decode: SchemaGetter.omit(), encode: SchemaGetter.omit() })) } },
) {
    static readonly #byReason = {
        Unauthorized: { code: -32_001, status: 'Unauthorized' },
        Forbidden: { code: -32_003, status: 'Forbidden' },
        NotFound: { code: -32_004, status: 'NotFound' },
        InvalidArgument: { code: -32_602, status: 'BadRequest' },
        DeadlineExceeded: { code: -32_054, status: 'GatewayTimeout' },
        RateLimited: { code: -32_029, status: 'TooManyRequests' },
        Unavailable: { code: -32_053, status: 'ServiceUnavailable' },
    } as const satisfies Record<RpcError['reason']['_tag'], { readonly code: number; readonly status: HttpStatus.Literal }>;

    static readonly #title = (tag: RpcError['reason']['_tag']): string => String.noCase(tag, { transform: String.capitalize });

    static readonly JsonRpc: Schema.Codec<RpcError, { readonly code: number; readonly message: string; readonly data: unknown }> = Schema.Union(
        Struct.keys(RpcError.#byReason).map((tag): Schema.Codec<{ readonly code: number; readonly message: string; readonly data: Partial<Pick<RpcError, 'message'>> & Pick<RpcError, 'subject' | 'reason'> }, { readonly code: number; readonly message: string; readonly data: unknown }> =>
            Schema.Struct({ code: Schema.Literal(RpcError.#byReason[tag].code), message: Schema.Literal(RpcError.#title(tag)), data: Schema.Struct({ message: Schema.optionalKey(Schema.String), subject: Schema.String, reason: RpcError.fields.reason.cases[tag] }) }),
        ),
    ).pipe(Schema.decodeTo(Schema.toType(RpcError), SchemaTransformation.transform({ decode: ({ data }) => RpcError.of(data.reason, data.subject), encode: ({ code, message, reason, subject }) => ({ code, message: RpcError.#title(reason._tag), data: { message, subject, reason } }) })));

    get code(): number {
        return RpcError.#byReason[this.reason._tag].code;
    }

    [HttpServerRespondable.symbol]() {
        const { detail, retryAfter } = { detail: undefined, retryAfter: undefined, ...this.reason };
        const response = problemResponse(RpcError.#byReason[this.reason._tag].status, detail === undefined ? {} : { detail });
        return Effect.succeed(retryAfter !== undefined && Duration.isFinite(retryAfter) ? HttpServerResponse.setHeader(response, 'retry-after', retryAfter.pipe(Headers.retryAfterDuration, Headers.formatRetryAfter)) : response);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RpcError };
