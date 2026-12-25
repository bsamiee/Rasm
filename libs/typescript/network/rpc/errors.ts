import { ReasonError } from '@rasm/errors/reason';
import { problemResponse } from '@rasm/http/message/problem-response';
import { Duration, Effect, type LogLevel, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Headers, HttpServerRespondable, HttpServerResponse, type HttpStatus } from 'effect/http';

// --- [VALUES] --------------------------------------------------------------------------

const responses = {
    Unauthorized: { code: -32_001, status: 'Unauthorized', severity: 'Info' },
    Forbidden: { code: -32_003, status: 'Forbidden', severity: 'Info' },
    NotFound: { code: -32_004, status: 'NotFound', severity: 'Info' },
    InvalidArgument: { code: -32_602, status: 'BadRequest', severity: 'Info' },
    DeadlineExceeded: { code: -32_054, status: 'GatewayTimeout', severity: 'Error' },
    RateLimited: { code: -32_029, status: 'TooManyRequests', severity: 'Info' },
    Unavailable: { code: -32_053, status: 'ServiceUnavailable', severity: 'Error' },
} as const satisfies Record.ReadonlyRecord<string, { readonly code: number; readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>;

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
    { severity: Record.map(responses, ({ severity }) => severity), fields: { cause: Schema.optionalKey(Schema.Unknown).pipe(Schema.decodeTo(Schema.optionalKey(Schema.Unknown), { decode: SchemaGetter.omit(), encode: SchemaGetter.omit() })) } },
) {
    static readonly #title = (tag: RpcError['reason']['_tag']): string => String.noCase(tag, { transform: String.capitalize });

    static readonly JsonRpc: Schema.Codec<RpcError, { readonly code: number; readonly message: string; readonly data: unknown }> = Schema.Union(
        Struct.keys(responses).map((tag): Schema.Codec<{ readonly code: number; readonly message: string; readonly data: Pick<RpcError, 'subject' | 'reason'> & { readonly message?: string } }, { readonly code: number; readonly message: string; readonly data: unknown }> =>
            Schema.Struct({ code: Schema.Literal(responses[tag].code), message: Schema.Literal(RpcError.#title(tag)), data: Schema.Struct({ message: Schema.optionalKey(Schema.String), subject: Schema.String, reason: RpcError.fields.reason.cases[tag] }) }),
        ),
    ).pipe(Schema.decodeTo(Schema.toType(RpcError), SchemaTransformation.transform({ decode: ({ data }) => RpcError.of(data.reason, data.subject), encode: ({ code, message, reason, subject }) => ({ code, message: RpcError.#title(reason._tag), data: { message, subject, reason } }) })));

    get code(): number {
        return responses[this.reason._tag].code;
    }

    [HttpServerRespondable.symbol]() {
        const { detail, retryAfter } = { detail: undefined, retryAfter: undefined, ...this.reason };
        const response = problemResponse(responses[this.reason._tag].status, detail === undefined ? {} : { detail });
        return Effect.succeed(retryAfter !== undefined && Duration.isFinite(retryAfter) ? HttpServerResponse.setHeader(response, 'retry-after', retryAfter.pipe(Headers.retryAfterDuration, Headers.formatRetryAfter)) : response);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RpcError };
