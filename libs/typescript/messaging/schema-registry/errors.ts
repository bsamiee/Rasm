import { RestError } from '@confluentinc/schemaregistry';
import { isRetriable } from '@confluentinc/schemaregistry/dist/retry-helper.js';
import { ErrorReporter, type LogLevel, Match, Predicate, Record, Schema, String, Struct } from 'effect';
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
                Match.when(
                    (foreign: unknown): foreign is RestError => foreign instanceof RestError && isRetriable(foreign.status),
                    ({ status }) => ({ _tag: 'Unavailable', status }),
                ),
                Match.when(Match.instanceOf(RestError), ({ status, errorCode }) => ({ _tag: 'Rejected', status, errorCode })),
                Match.when(
                    (foreign: unknown) => Predicate.hasProperty(foreign, 'cause') && HttpClient.isTransientError(foreign.cause),
                    () => ({ _tag: 'Unavailable' }),
                ),
                Match.orElse(() => ({ _tag: 'Serialization' })),
            ),
            subject,
        )(cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return Match.value(this.reason).pipe(
            Match.withReturnType<LogLevel.Severity>(),
            Match.tag('Unavailable', () => 'Warn'),
            Match.tag('Rejected', 'Configuration', () => 'Error'),
            Match.orElse(() => 'Info'),
        );
    }

    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return { reason: this.reason._tag, subject: this.subject };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaRegistryError };
