import { ReasonError } from '@rasm/errors/reason';
import { identity, Match, Schema, Struct } from 'effect';
import { HttpClient, HttpClientError } from 'effect/http';

// --- [VALUES] --------------------------------------------------------------------------

const invalidSchemaCodes: ReadonlySet<number> = new Set([422, 42_201]);
const reasonsByStatus = new Map([[401, 'AccessDenied' as const], [403, 'AccessDenied' as const], [404, 'NotFound' as const], [409, 'Incompatible' as const], ...[408, 429, 500, 502, 503, 504].map((status) => [status, 'Unavailable'] as const)]);

// --- [TYPES] ---------------------------------------------------------------------------

class SchemaRegistryError extends ReasonError.tagged<SchemaRegistryError>()(
    'SchemaRegistryError',
    { ...Struct.Record(['NotFound', 'Incompatible', 'InvalidSchema', 'AccessDenied', 'Rejected', 'Unavailable'], { errorCode: Schema.optionalKey(Schema.Finite) }), ...Struct.Record(['ConditionFailed', 'RuleFailed'], { rule: Schema.String }), Serialization: {}, Configuration: {} },
    { severity: { NotFound: 'Info', Incompatible: 'Warn', Unavailable: 'Warn', ConditionFailed: 'Info', Serialization: 'Info' } },
) {
    static readonly classify: (cause: unknown, subject: string, otherwise: 'Configuration' | 'Serialization') => SchemaRegistryError = Match.fn((...[cause]: Parameters<typeof SchemaRegistryError.classify>) => cause).pipe(
        Match.withReturnType<SchemaRegistryError>(),
        Match.when(Match.instanceOf(SchemaRegistryError), identity<SchemaRegistryError>),
        Match.when(Schema.is(Schema.Struct({ cause: Schema.instanceOf(SchemaRegistryError) })), ({ cause }) => cause),
        Match.when(Schema.is(Schema.Struct({ status: Schema.Finite, errorCode: Schema.Finite })), ({ status, errorCode }, cause, subject) =>
            SchemaRegistryError.of({ _tag: invalidSchemaCodes.has(errorCode) ? 'InvalidSchema' : (reasonsByStatus.get(status) ?? 'Rejected'), ...(errorCode > 0 && { errorCode }) }, subject, cause),
        ),
        Match.when({ cause: HttpClientError.isHttpClientError }, (error, cause, subject) => SchemaRegistryError.of({ _tag: HttpClient.isTransientError(error.cause) ? 'Unavailable' : 'Configuration' }, subject, cause)),
        Match.orElse((_, cause, subject, otherwise) => SchemaRegistryError.of({ _tag: otherwise }, subject, cause)),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaRegistryError };
