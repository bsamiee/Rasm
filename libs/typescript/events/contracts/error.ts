import { Array, Effect, ErrorReporter, type LogLevel, Option, type Record, Schema, SchemaGetter, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const restTagByStatus = new Map<number, 'SchemaNotFound' | 'Incompatible'>([
    [404, 'SchemaNotFound'],
    [409, 'Incompatible'],
    [422, 'Incompatible'],
]);

// --- [MODELS] --------------------------------------------------------------------------

const OptionalFinite = Schema.optionalKey(Schema.Finite).pipe(Schema.catchDecoding(() => Effect.succeedNone));
const OptionalNonEmptyString = Schema.optionalKey(Schema.NonEmptyString).pipe(Schema.catchDecoding(() => Effect.succeedNone));

const RestFields = {
    status: Schema.optionalKey(Schema.Finite),
    errorCode: Schema.optionalKey(Schema.Finite),
} as const;

class DirectRest extends Schema.Opaque<DirectRest>()(
    Schema.Struct({
        status: Schema.Finite,
        errorCode: OptionalFinite,
    }),
) {}

// --- [ERRORS] --------------------------------------------------------------------------

class ContractError extends Schema.TaggedError<ContractError, { readonly brand: unique symbol }>()('ContractError', {
    reason: Schema.TaggedUnion({
        Rest: RestFields,
        WireFormat: { detail: Schema.String },
        SchemaNotFound: RestFields,
        Incompatible: RestFields,
        Serialization: { detail: Schema.optionalKey(Schema.String) },
        RuleViolation: { ruleName: Schema.optionalKey(Schema.String), detail: Schema.optionalKey(Schema.String) },
        Configuration: { detail: Schema.String },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: ContractError['reason'], subject: string) => {
        const details = ContractError.fields.reason.match(reason, {
            Rest: formatRestDetail,
            WireFormat: ({ detail }) => [detail],
            SchemaNotFound: formatRestDetail,
            Incompatible: formatRestDetail,
            Serialization: ({ detail }) => Array.fromNullishOr(detail),
            RuleViolation: ({ ruleName, detail }) => [...Array.fromNullishOr(ruleName), ...Array.fromNullishOr(detail)],
            Configuration: ({ detail }) => [detail],
        });
        const message = [subject, String.noCase(reason._tag), ...details].filter(String.isNonEmpty).join(' ');
        return (cause?: unknown) => ContractError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message });
    };

    static readonly configuration =
        (subject: string, fallback: string) =>
        (cause?: unknown): ContractError =>
            ContractError.of({ _tag: 'Configuration', detail: Error.isError(cause) && String.isNonEmpty(cause.message) ? cause.message : fallback }, subject)(cause);

    static readonly fromForeign =
        (subject: string) =>
        (cause: unknown): ContractError => {
            const errorDetail = Error.isError(cause) && String.isNonEmpty(cause.message) ? { detail: cause.message } : {};
            const classify = (): ContractError => {
                const reason = Option.map(decodeForeignRest(cause), (rest): ContractError['reason'] => ({ _tag: restTagByStatus.get(rest.status) ?? 'Rest', ...rest })).pipe(
                    Option.orElse(() =>
                        Option.map(decodeRuleCarrier(cause), ({ rule: { name }, message }): ContractError['reason'] => ({
                            _tag: 'RuleViolation',
                            ...(name === undefined ? {} : { ruleName: name }),
                            ...(message === undefined ? {} : { detail: message }),
                        })),
                    ),
                    Option.orElse((): Option.Option<ContractError['reason']> => (Error.isError(cause) && (isRuleErrorName(cause.name) || isRuleErrorName(cause.constructor.name)) ? Option.some({ _tag: 'RuleViolation', ...errorDetail }) : Option.none())),
                    Option.orElse((): Option.Option<ContractError['reason']> => (isTransientNetwork(cause) || (Error.isError(cause) && isTransientNetwork(cause.cause)) ? Option.some({ _tag: 'Rest' }) : Option.none())),
                    Option.getOrElse((): ContractError['reason'] => ({ _tag: 'Serialization', ...errorDetail })),
                );
                return ContractError.of(reason, subject)(cause);
            };
            return isContractError(cause) ? cause : classify();
        };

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

const isContractError = Schema.is(ContractError);
const isRuleErrorName = Schema.is(Schema.Literals(['RuleError', 'RuleConditionError', 'ValidationError']));
const isTransientNetwork = Schema.is(
    Schema.Struct({
        code: Schema.Literals(['ECONNREFUSED', 'ECONNRESET', 'ETIMEDOUT', 'ENOTFOUND', 'EAI_AGAIN', 'EPIPE', 'ECONNABORTED', 'ERR_NETWORK']),
    }),
);
const decodeRuleCarrier = Schema.decodeUnknownOption(
    Schema.Struct({
        rule: Schema.Struct({ name: OptionalNonEmptyString }),
        message: OptionalNonEmptyString,
    }),
);
const decodeForeignRest = Schema.decodeUnknownOption(
    Schema.Union([
        Schema.Struct({
            response: Schema.Struct({
                status: Schema.Finite,
                data: Schema.optionalKey(Schema.Struct({ error_code: OptionalFinite })).pipe(Schema.catchDecoding(() => Effect.succeedNone)),
            }),
        }).pipe(
            Schema.decodeTo(DirectRest, {
                decode: SchemaGetter.transform(({ response: { status, data } }) =>
                    DirectRest.make({
                        status,
                        ...(data?.error_code === undefined ? {} : { errorCode: data.error_code }),
                    }),
                ),
                encode: SchemaGetter.forbiddenEncoding,
            }),
        ),
        DirectRest,
    ]),
);

const severityByReason = {
    Rest: 'Error',
    WireFormat: 'Info',
    SchemaNotFound: 'Info',
    Incompatible: 'Warn',
    Serialization: 'Info',
    RuleViolation: 'Warn',
    Configuration: 'Error',
} as const satisfies Record.ReadonlyRecord<ContractError['reason']['_tag'], LogLevel.Severity>;

const formatRestDetail = ({ status, errorCode }: Omit<Extract<ContractError['reason'], { readonly _tag: 'Rest' }>, '_tag'>): readonly string[] => [...(status === undefined ? [] : [`status ${status}`]), ...(errorCode === undefined ? [] : [`code ${errorCode}`])];

// --- [EXPORTS] -------------------------------------------------------------------------

export { ContractError };
