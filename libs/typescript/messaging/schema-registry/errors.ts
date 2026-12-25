import { ReasonError } from '@rasm/errors/reason';
import { Match, Schema } from 'effect';
import { HttpClient, HttpClientError } from 'effect/http';

// --- [VALUES] --------------------------------------------------------------------------

const answers = new Map([[401, 'AccessDenied' as const], [403, 'AccessDenied' as const], [404, 'NotFound' as const], [409, 'Incompatible' as const], ...[408, 429, 500, 502, 503, 504].map((status) => [status, 'Unavailable'] as const)]);
const invalidSchema: ReadonlySet<number> = new Set([422, 42_201]);
const answer = { errorCode: Schema.Finite };

// --- [TYPES] ---------------------------------------------------------------------------

class SchemaRegistryError extends ReasonError.tagged<SchemaRegistryError>()(
    'SchemaRegistryError',
    { NotFound: answer, Incompatible: answer, InvalidSchema: answer, AccessDenied: answer, Rejected: answer, Unavailable: { errorCode: Schema.optionalKey(Schema.Finite) }, Serialization: {}, Configuration: {} },
    { severity: { NotFound: 'Info', Incompatible: 'Warn', Unavailable: 'Warn', Serialization: 'Info' } },
) {
    static readonly classify =
        (subject: string, unknown: 'Configuration' | 'Serialization' = 'Configuration') =>
        (cause: unknown) =>
            SchemaRegistryError.of(
                Match.value(cause).pipe(
                    Match.withReturnType<SchemaRegistryError['reason']>(),
                    Match.when(isAnswer, ({ status, errorCode }) => ({ _tag: invalidSchema.has(errorCode) ? 'InvalidSchema' : (answers.get(status) ?? 'Rejected'), errorCode })),
                    Match.when({ cause: HttpClientError.isHttpClientError }, ({ cause: failure }) => ({ _tag: HttpClient.isTransientError(failure) ? 'Unavailable' : 'Configuration' })),
                    Match.orElse(() => ({ _tag: unknown })),
                ),
                subject,
                cause,
            );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAnswer = Schema.is(Schema.Struct({ status: Schema.Finite, ...answer }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaRegistryError };
