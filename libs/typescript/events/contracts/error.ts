import { RestError, RuleConditionError, RuleError } from '@confluentinc/schemaregistry';
import { ErrorReporter, type LogLevel, Match, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Rest = { status: Schema.optionalKey(Schema.Finite), errorCode: Schema.optionalKey(Schema.Finite) };
const Transient = Schema.Struct({ code: Schema.Literals(['ECONNREFUSED', 'ECONNRESET', 'ETIMEDOUT', 'ENOTFOUND', 'EAI_AGAIN', 'EPIPE', 'ECONNABORTED', 'ERR_NETWORK']) });

// --- [ERRORS] --------------------------------------------------------------------------

class ContractError extends Schema.TaggedError<ContractError, { readonly brand: unique symbol }>()('ContractError', {
    reason: Schema.TaggedUnion({
        Rest,
        SchemaNotFound: Rest,
        Incompatible: Rest,
        WireFormat: { part: Schema.Literals(['frame', 'magicByte', 'schemaId', 'messageIndexes', 'header', 'trailingBytes']), received: Schema.optional(Schema.Union([Schema.Finite, Schema.BigInt])) },
        Serialization: {},
        RuleViolation: { ruleName: Schema.optional(Schema.String) },
        Configuration: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: ContractError['reason'], subject: string) => (cause?: unknown) =>
        ContractError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.noCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag'])).filter(Predicate.isNotUndefined)].join(' ') });

    static readonly fromForeign =
        (subject: string) =>
        (cause: unknown): ContractError =>
            Schema.is(ContractError)(cause) ? cause : ContractError.of(foreignReason(cause), subject)(cause);

    // --- [CLASSIFICATION]

    get isRetryable(): boolean {
        return this.reason._tag === 'Rest' && (this.reason.status === undefined || this.reason.status === 408 || this.reason.status === 429 || this.reason.status >= 500);
    }

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.isRetryable ? 'Warn' : severityByReason[this.reason._tag];
    }

    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return { reason: this.reason._tag, subject: this.subject };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const restTags = new Map<number, 'SchemaNotFound' | 'Incompatible'>([
    [404, 'SchemaNotFound'],
    [409, 'Incompatible'],
    [422, 'Incompatible'],
]);

const foreignReason = Match.type<unknown>().pipe(
    Match.withReturnType<ContractError['reason']>(),
    Match.when(Match.instanceOf(RestError), ({ status, errorCode }) => ({ _tag: restTags.get(status) ?? 'Rest', status, errorCode })),
    Match.when(Match.instanceOf(RuleConditionError), ({ rule }) => ({ _tag: 'RuleViolation', ruleName: rule.name })),
    Match.when(Match.instanceOf(RuleError), () => ({ _tag: 'RuleViolation' })),
    Match.when(Schema.is(Schema.Union([Transient, Schema.Struct({ cause: Transient })])), () => ({ _tag: 'Rest' })),
    Match.orElse(() => ({ _tag: 'Serialization' })),
);

const severityByReason = {
    Rest: 'Error',
    SchemaNotFound: 'Info',
    Incompatible: 'Warn',
    WireFormat: 'Info',
    Serialization: 'Info',
    RuleViolation: 'Warn',
    Configuration: 'Error',
} as const satisfies Record.ReadonlyRecord<ContractError['reason']['_tag'], LogLevel.Severity>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ContractError };
