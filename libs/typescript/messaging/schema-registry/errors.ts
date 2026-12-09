import { RestError } from '@confluentinc/schemaregistry';
import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Match, Schema } from 'effect';
import { HttpClient } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const retriableStatuses: ReadonlySet<number> = new Set([408, 429, 500, 502, 503, 504]);

// --- [ERRORS] --------------------------------------------------------------------------

class SchemaRegistryError extends Schema.TaggedError<SchemaRegistryError, { readonly brand: unique symbol }>()(
    'SchemaRegistryError',
    ReasonError.fields({
        Unavailable: { status: Schema.optionalKey(Schema.Finite) },
        Rejected: { status: Schema.Finite, errorCode: Schema.Finite },
        Serialization: {},
        Configuration: {},
    }),
) {
    // --- [DESCRIPTORS]

    static readonly #severityByReason = {
        Unavailable: 'Warn',
        Rejected: 'Error',
        Serialization: 'Info',
        Configuration: 'Error',
    } as const satisfies Record<SchemaRegistryError['reason']['_tag'], LogLevel.Severity>;

    // --- [CONSTRUCTORS]

    static readonly of = (reason: SchemaRegistryError['reason'], subject: string, cause?: unknown) => SchemaRegistryError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: SchemaRegistryError['reason'], subject: string) => (cause?: unknown) => SchemaRegistryError.of(reason, subject, cause);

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

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SchemaRegistryError.#severityByReason[this.reason._tag];
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaRegistryError };
