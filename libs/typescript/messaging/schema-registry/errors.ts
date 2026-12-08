import { RestError } from '@confluentinc/schemaregistry';
import { isRetriable } from '@confluentinc/schemaregistry/dist/retry-helper.js';
import { ErrorReporter, type LogLevel, Match, Record, Schema, String, Struct } from 'effect';
import { HttpClient } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class SchemaRegistryError extends Schema.TaggedError<SchemaRegistryError, { readonly brand: unique symbol }>()('SchemaRegistryError', {
    reason: Schema.TaggedUnion({
        Unavailable: { status: Schema.optionalKey(Schema.Finite) },
        Rejected: { status: Schema.Finite, errorCode: Schema.Finite },
        Serialization: {},
        Configuration: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: SchemaRegistryError['reason'], subject: string) => (cause?: unknown) => SchemaRegistryError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.noCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });

    static readonly fromForeign = (subject: string) => (cause: unknown) =>
        SchemaRegistryError.of(
            Match.value(cause).pipe(
                Match.withReturnType<SchemaRegistryError['reason']>(),
                Match.when(Match.instanceOf(RestError), ({ status, errorCode }) => (isRetriable(status) ? { _tag: 'Unavailable', status } : { _tag: 'Rejected', status, errorCode })),
                Match.when({ cause: HttpClient.isTransientError }, () => ({ _tag: 'Unavailable' })),
                Match.orElse(() => ({ _tag: 'Serialization' })),
            ),
            subject,
        )(cause);

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = ({ Unavailable: 'Warn', Rejected: 'Error', Serialization: 'Info', Configuration: 'Error' } as const)[this.reason._tag];

    override readonly [ErrorReporter.attributes] = { reason: this.reason._tag, subject: this.subject };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaRegistryError };
