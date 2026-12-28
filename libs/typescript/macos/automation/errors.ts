import { ReasonError } from '@rasm/errors/reason';
import { SearchError } from '@rasm/search/errors';
import { Effect, ErrorReporter, Formatter, type LogLevel, Predicate, Record, Result, Schema, SchemaTransformation, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SEVERITY = {
    absent: 'Info',
    accessibilityResponse: 'Warn',
    alreadyRunning: 'Info',
    atCapacity: 'Warn',
    cancelled: 'Info',
    circuitOpen: 'Warn',
    deadlineExpired: 'Warn',
    displayAsleep: 'Info',
    dropRefused: 'Info',
    ended: 'Error',
    foregroundRequired: 'Info',
    foreign: 'Error',
    hardwareButtonHeld: 'Info',
    invalidReply: 'Warn',
    launchTimedOut: 'Warn',
    noBackingStore: 'Warn',
    noChangeSeen: 'Info',
    notOnConsole: 'Info',
    notOpen: 'Info',
    outsideWindow: 'Info',
    pastReplyDeadline: 'Warn',
    reported: 'Warn',
    screenLocked: 'Info',
    startsWindowDrag: 'Info',
    unanswered: 'Warn',
    unansweredMayHaveRun: 'Warn',
    undelivered: 'Warn',
    unresponsive: 'Warn',
    unsupportedOpenParameters: 'Info',
} as const satisfies Record<string, LogLevel.Severity>;

// --- [TYPES] ---------------------------------------------------------------------------

const Reason = Schema.TaggedUnion({ ...Record.map(SEVERITY, () => ({})), reported: { code: Schema.String } });
const failureFields = { message: Schema.String, recoverySuggestion: Schema.optionalKey(Schema.String), cause: Schema.optionalKey(Schema.suspend((): Schema.Codec<AutomationError | SearchError, unknown> => AutomationError.Thrown)) };

class AutomationError extends Schema.TaggedError<AutomationError, { readonly brand: unique symbol }>()('AutomationError', {
    domain: Schema.String.pipe(Schema.withConstructorDefault(Effect.succeed('AutomationError'))),
    reason: Reason,
    values: Schema.Array(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    message: Schema.String,
    recoverySuggestion: Schema.optionalKey(Schema.String),
    cause: Schema.optionalKey(Schema.Defect()),
}) {
    static readonly of = (reason: AutomationError['reason'], subject: string, { values = [], ...rest }: Partial<Pick<AutomationError, 'values' | 'recoverySuggestion' | 'cause'>> = {}): AutomationError =>
        AutomationError.make({ reason, values, message: [subject, String.noCase(codeOf(reason)), values.join(', ')].filter(String.isNonEmpty).join(' '), ...rest });

    static readonly classify = (thrown: unknown, ...above: readonly unknown[]): AutomationError | SearchError =>
        isThrown(thrown)
            ? thrown
            : AutomationError.make({
                  reason: { _tag: 'foreign' },
                  ...(Predicate.isError(thrown)
                      ? {
                            domain: textOf(thrown.name),
                            message: textOf(thrown.message),
                            ...('recoverySuggestion' in thrown && Predicate.isString(thrown.recoverySuggestion) && { recoverySuggestion: thrown.recoverySuggestion }),
                            ...(thrown.cause !== undefined && ![thrown, ...above].includes(thrown.cause) && { cause: AutomationError.classify(thrown.cause, thrown, ...above) }),
                        }
                      : { domain: 'Defect', message: textOf(thrown) }),
              });

    static readonly toResult = <A, E, R>(effect: Effect.Effect<A, E, R>) => effect.pipe(Effect.mapError(AutomationError.classify), Effect.result);

    static readonly hasReason =
        (...tags: readonly AutomationError['reason']['_tag'][]) =>
        (failure: unknown): failure is AutomationError =>
            Schema.is(AutomationError)(failure) && tags.includes(failure.reason._tag);

    // --- [CODECS]

    static readonly Json: Schema.Codec<AutomationError, unknown> = Schema.Union([Schema.Struct({ _tag: Schema.String, reason: Schema.String, values: Schema.Array(Schema.String), ...failureFields }), Schema.Struct({ name: Schema.String, ...failureFields })]).pipe(
        Schema.decodeTo(
            Schema.toType(AutomationError),
            SchemaTransformation.transform({
                decode: (wire) => AutomationError.make('name' in wire ? { ...Struct.omit(wire, ['name']), domain: wire.name, reason: { _tag: 'foreign' } } : { ...Struct.omit(wire, ['_tag']), domain: wire._tag, reason: reasonOf(wire.reason) }),
                encode: (error) => {
                    const { domain, reason, values, message, recoverySuggestion, cause } = error;
                    return {
                        ...Reason.matchOrElse(reason, { foreign: () => ({ name: domain }) }, (automationReason) => ({ _tag: domain, reason: codeOf(automationReason), values })),
                        message,
                        ...(recoverySuggestion !== undefined && { recoverySuggestion }),
                        ...(cause !== undefined && { cause: AutomationError.classify(cause, error) }),
                    };
                },
            }),
        ),
    );
    static readonly Thrown: Schema.Codec<AutomationError | SearchError, unknown> = Schema.Union([SearchError, AutomationError.Json]);
    static readonly Result = <A extends Schema.Top>(value: A): Schema.Codec<Result.Result<A['Type'], AutomationError | SearchError>, unknown, A['DecodingServices'], A['EncodingServices']> & { readonly success: A } =>
        Object.assign(
            Schema.Union([
                Schema.Unknown.pipe(
                    Schema.refine((input): input is { readonly $error: unknown } => Predicate.hasProperty(input, '$error') && Struct.keys(input).length === 1, { expected: '$error alone' }),
                    Schema.decodeTo(Schema.Struct({ $error: Schema.Union([AutomationError.Thrown, Unread]) })),
                    Schema.decodeTo(Schema.toType(Schema.Result(Schema.Never, AutomationError.Thrown)), SchemaTransformation.transform({ decode: ({ $error }) => Result.fail($error), encode: (failed) => ({ $error: Result.merge(failed) }) })),
                ),
                value.pipe(Schema.decodeTo(Schema.toType(Schema.Result(value, Schema.Never)), SchemaTransformation.transform({ decode: Result.succeed, encode: Result.merge }))),
            ]),
            { success: value },
        );

    // --- [REPORTING]

    override get name(): string {
        return this.domain;
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const codeOf = Reason.matchOrElse({ reported: ({ code }) => code }, ({ _tag }): string => _tag);
const isNamed = Schema.is(Schema.Literals(Struct.keys(Struct.omit(SEVERITY, ['foreign', 'reported']))));
const reasonOf = (code: string) => (isNamed(code) ? Reason.cases[code].make({}) : Reason.cases.reported.make({ code }));
const isThrown = Schema.is(Schema.Union([AutomationError, SearchError]));
const textOf = (value: unknown) => (Predicate.isString(value) ? value : Formatter.format(value));
const Unread = Schema.Json.pipe(Schema.decodeTo(Schema.toType(AutomationError), SchemaTransformation.transform({ decode: (unread) => AutomationError.make({ domain: 'Defect', reason: { _tag: 'foreign' }, message: textOf(unread) }), encode: Struct.get('message') })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationError };
