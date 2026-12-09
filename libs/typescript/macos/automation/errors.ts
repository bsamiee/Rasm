import { ReasonError } from '@rasm/errors/reason';
import { SearchError } from '@rasm/search/errors';
import { Array, Data, Effect, ErrorReporter, Formatter, type LogLevel, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACTIONABLE = ['NotOpen', 'Absent', 'Undelivered', 'NoChangeSeen', 'UnansweredMayHaveRun', 'NoBackingStore', 'FrontElsewhere', 'AlreadyRunning', 'Cancelled', 'Ended'] as const;
const cases = {
    NotOpen: {},
    Absent: {},
    Undelivered: {},
    NoChangeSeen: {},
    UnansweredMayHaveRun: {},
    NoBackingStore: {},
    FrontElsewhere: {},
    AlreadyRunning: {},
    Cancelled: {},
    Ended: {},
    Reported: { code: Schema.String, module: Schema.optionalKey(Schema.String) },
} as const;
const SEVERITY = {
    NotOpen: 'Info',
    Absent: 'Info',
    NoChangeSeen: 'Info',
    AlreadyRunning: 'Info',
    Cancelled: 'Info',
    Undelivered: 'Warn',
    UnansweredMayHaveRun: 'Warn',
    NoBackingStore: 'Warn',
    FrontElsewhere: 'Warn',
    Reported: 'Warn',
    Ended: 'Error',
} as const satisfies Record<keyof typeof cases, LogLevel.Severity>;

// --- [ERRORS] --------------------------------------------------------------------------

class ForeignError extends Data.Error<{ readonly message: string; readonly recoverySuggestion?: string | undefined; readonly cause?: unknown }> {
    override readonly name = 'ForeignError';
}

class AutomationError extends Schema.TaggedError<AutomationError, { readonly brand: unique symbol }>()('AutomationError', {
    ...ReasonError.fields(cases),
    values: Schema.Array(Schema.String),
    recoverySuggestion: Schema.optionalKey(Schema.String),
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (
        reason: AutomationError['reason'],
        subject: string,
        options?: {
            readonly values?: readonly string[];
            readonly recoverySuggestion?: string;
            readonly cause?: unknown;
            readonly message?: string;
        },
    ) =>
        AutomationError.make({
            reason,
            subject,
            values: options?.values ?? [],
            ...(options?.recoverySuggestion === undefined ? {} : { recoverySuggestion: options.recoverySuggestion }),
            ...(options?.cause === undefined ? {} : { cause: options.cause }),
            message: options?.message ?? [ReasonError.format(reason, subject), ...(options?.values !== undefined && Array.isReadonlyArrayNonEmpty(options.values) ? [`(${options.values.join(', ')})`] : [])].join(' '),
        });
    static readonly from = (reason: AutomationError['reason'], subject: string) => (cause?: unknown) => AutomationError.of(reason, subject, { cause });

    // --- [SCHEMAS]

    static readonly Stated: Schema.Codec<
        AutomationError,
        {
            readonly _tag?: string;
            readonly subject: string;
            readonly reason: string;
            readonly values: readonly string[];
            readonly message: string;
            readonly recoverySuggestion?: string;
            readonly cause?: unknown;
        }
    > = Schema.Struct({
        _tag: Schema.optionalKey(Schema.String),
        subject: Schema.String,
        reason: Schema.String,
        values: Schema.Array(Schema.String),
        message: Schema.String,
        recoverySuggestion: Schema.optionalKey(Schema.String),
        cause: Schema.optionalKey(Schema.suspend((): Schema.Codec<unknown> => AutomationError.Thrown)),
    }).pipe(
        Schema.decodeTo(
            Schema.instanceOf(AutomationError),
            SchemaTransformation.transform({
                decode: ({ _tag, subject, reason, values, message, recoverySuggestion, cause }) =>
                    AutomationError.of(
                        Option.match(_tag === undefined || _tag === 'AutomationError' ? Array.findFirst(ACTIONABLE, (held) => held === String.capitalize(reason)) : Option.none(), {
                            onSome: (matched) => ({ _tag: matched }),
                            onNone: () => ({ _tag: 'Reported', code: reason, ...(_tag !== undefined && _tag !== 'AutomationError' ? { module: _tag } : {}) }),
                        }),
                        subject,
                        {
                            values,
                            message,
                            ...(recoverySuggestion === undefined ? {} : { recoverySuggestion }),
                            ...(cause === undefined ? {} : { cause }),
                        },
                    ),
                encode: ({ reason, subject, values, message, recoverySuggestion, cause }) => ({
                    _tag: reason._tag === 'Reported' && reason.module !== undefined ? reason.module : 'AutomationError',
                    subject,
                    reason: reason._tag === 'Reported' ? reason.code : String.uncapitalize(reason._tag),
                    values,
                    message,
                    ...(recoverySuggestion === undefined ? {} : { recoverySuggestion }),
                    ...(cause === undefined ? {} : { cause: normalizeCause(cause) }),
                }),
            }),
        ),
    );
    static readonly Foreign: Schema.Codec<
        Error,
        {
            readonly name: string;
            readonly message: string;
            readonly recoverySuggestion?: string;
            readonly cause?: unknown;
        }
    > = Schema.Struct({
        name: Schema.String,
        message: Schema.String,
        recoverySuggestion: Schema.optionalKey(Schema.String),
        cause: Schema.optionalKey(Schema.suspend((): Schema.Codec<unknown> => AutomationError.Thrown)),
    }).pipe(
        Schema.decodeTo(
            Schema.ErrorInstance(),
            SchemaTransformation.transform<
                Error,
                {
                    readonly name: string;
                    readonly message: string;
                    readonly recoverySuggestion?: string;
                    readonly cause?: unknown;
                }
            >({
                decode: (input) => makeForeignError(input),
                encode: (error) => ({
                    name: error.name,
                    message: error.message,
                    ...(error instanceof ForeignError && error.recoverySuggestion !== undefined ? { recoverySuggestion: error.recoverySuggestion } : {}),
                    ...(error.cause === undefined ? {} : { cause: normalizeCause(error.cause) }),
                }),
            }),
        ),
    );
    static readonly Thrown: Schema.Codec<SearchError | AutomationError | Error, unknown> = Schema.Union([SearchError, AutomationError.Stated, AutomationError.Foreign]);
    static readonly Result = <A extends Schema.Top>(value: A): Schema.Codec<Result.Result<A['Type'], typeof AutomationError.Thrown.Type>, unknown, A['DecodingServices'], A['EncodingServices']> & { readonly success: A } => {
        const result = Schema.toType(Schema.Result(value, AutomationError.Thrown));
        return Object.assign(
            Schema.Union([
                Schema.Unknown.pipe(
                    Schema.refine((input): input is { readonly $error: unknown } => Predicate.isObject(input) && Record.keys(input).length === 1 && '$error' in input, { expected: 'single-key $error envelope' }),
                    Schema.decodeTo(Schema.Struct({ $error: AutomationError.Thrown })),
                    Schema.decodeTo(result, {
                        decode: SchemaGetter.transform(({ $error }) => Result.fail($error)),
                        encode: SchemaGetter.transformEffect((held, options) => Result.match(held, { onFailure: ($error) => Effect.succeed({ $error }), onSuccess: () => Effect.fail(new SchemaIssue.InvalidValue({ message: 'failure result' }, held, options)) })),
                    }),
                ),
                value.pipe(
                    Schema.decodeTo(result, {
                        decode: SchemaGetter.transform(Result.succeed),
                        encode: SchemaGetter.transformEffect((held, options) => Result.match(held, { onSuccess: Effect.succeed, onFailure: () => Effect.fail(new SchemaIssue.InvalidValue({ message: 'success result' }, held, options)) })),
                    }),
                ),
            ]),
            { success: value },
        );
    };

    // --- [REPORTING]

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

const makeForeignError = ({ name, message, recoverySuggestion, cause }: { readonly name: string; readonly message: string; readonly recoverySuggestion?: string; readonly cause?: unknown }): ForeignError =>
    Object.defineProperty(
        new ForeignError({
            message,
            ...(recoverySuggestion === undefined ? {} : { recoverySuggestion }),
            ...(cause === undefined ? {} : { cause }),
        }),
        'name',
        { value: name, configurable: true, writable: true },
    );

const normalizeCause = (cause: unknown): Error => (Error.isError(cause) ? cause : makeForeignError({ name: 'Defect', message: Formatter.format(cause) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationError };
