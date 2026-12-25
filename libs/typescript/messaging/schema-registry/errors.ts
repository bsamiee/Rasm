import { RestError } from '@confluentinc/schemaregistry';
import { ReasonError } from '@rasm/errors/reason';
import { Match, Schema } from 'effect';
import { HttpClient } from 'effect/http';

// --- [VALUES] --------------------------------------------------------------------------

const retriableStatuses: ReadonlySet<number> = new Set([408, 429, 500, 502, 503, 504]);

// --- [TYPES] ---------------------------------------------------------------------------

class SchemaRegistryError extends ReasonError.tagged<SchemaRegistryError>()(
    'SchemaRegistryError',
    { Unavailable: { status: Schema.optionalKey(Schema.Finite) }, Rejected: { status: Schema.Finite, errorCode: Schema.Finite }, Serialization: {}, Configuration: {} },
    { severity: { Unavailable: 'Warn', Serialization: 'Info' } },
) {
    static readonly fromForeign = (subject: string) => (cause: unknown) =>
        SchemaRegistryError.of(
            Match.value(cause).pipe(
                Match.withReturnType<SchemaRegistryError['reason']>(),
                Match.when(Match.instanceOf(RestError), ({ status, errorCode }) => (retriableStatuses.has(status) ? { _tag: 'Unavailable', status } : { _tag: 'Rejected', status, errorCode })),
                Match.when({ cause: HttpClient.isTransientError }, () => ({ _tag: 'Unavailable' })),
                Match.orElse(() => ({ _tag: 'Serialization' })),
            ),
            subject,
            cause,
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaRegistryError };
