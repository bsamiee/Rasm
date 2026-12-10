import { ReasonError } from '@rasm/errors/reason';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, ErrorReporter, Formatter, type LogLevel, Match, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type CauseValue = SearchError | AutomationError | ForeignError;
type CauseSchema = Schema.Codec<CauseValue, unknown>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CASES = {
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
const ACTIONABLE = Record.keys(CASES).filter((tag): tag is Exclude<keyof typeof CASES, 'Reported'> => tag !== 'Reported');
const ACTIONABLE_BY_REASON: Record<string, (typeof ACTIONABLE)[number]> = Record.fromEntries(ACTIONABLE.map((tag) => [String.uncapitalize(tag), tag]));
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
} as const satisfies Record<keyof typeof CASES, LogLevel.Severity>;

// --- [ERRORS] --------------------------------------------------------------------------

class ForeignError extends Schema.Error<ForeignError, { readonly brand: unique symbol }>('ForeignError')({
    domain: Schema.String,
    message: Schema.String,
    recoverySuggestion: Schema.optionalKey(Schema.String),
}) {
    static readonly of = ({ name, message, recoverySuggestion, cause }: { readonly name: string; readonly message: string; readonly recoverySuggestion?: string; readonly cause?: CauseValue }): ForeignError =>
        attachCause(ForeignError.make({ domain: name, message, ...(recoverySuggestion === undefined ? {} : { recoverySuggestion }) }), cause);

    override get name(): string {
        return this.domain;
    }
}

class AutomationError extends Schema.TaggedError<AutomationError, { readonly brand: unique symbol }>()('AutomationError', {
    ...ReasonError.schemaFields(CASES),
    reason: ReasonError.schemaFields(CASES).reason.pipe(Schema.check(Schema.makeFilter((reason) => !(reason._tag === 'Reported' && ((reason.module === undefined && Record.has(ACTIONABLE_BY_REASON, reason.code)) || reason.module === 'AutomationError')), { expected: 'non-colliding AutomationError reason' }))),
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
    ): AutomationError =>
        attachCause(
            AutomationError.make({
                reason,
                subject,
                values: options?.values ?? [],
                ...(options?.recoverySuggestion === undefined ? {} : { recoverySuggestion: options.recoverySuggestion }),
                message: options?.message ?? [subject, String.noCase(reason._tag === 'Reported' ? reason.code : reason._tag), ...(options?.values !== undefined && Array.isReadonlyArrayNonEmpty(options.values) ? [options.values.join(', ')] : [])].join(' '),
            }),
            options?.cause,
        );
    static readonly normalize = (cause: unknown): CauseValue => normalizeCause(cause, 0);

    // --- [SCHEMAS]

    static readonly #tag = AutomationError.fields._tag.schema.literal;
    static readonly #makeStated = (causeSchema?: CauseSchema, causeDepth = 1) =>
        Schema.Struct({
            _tag: Schema.String.pipe(Schema.refine((tag): tag is string => tag !== 'SearchError', { expected: 'non-SearchError module tag' })),
            subject: Schema.String,
            reason: Schema.String,
            values: Schema.Array(Schema.String),
            message: Schema.String,
            recoverySuggestion: Schema.optionalKey(Schema.String),
            cause: (causeSchema ?? Schema.Never).pipe(Schema.optionalKey),
        }).pipe(
            Schema.decodeTo(
                Schema.instanceOf(AutomationError),
                SchemaTransformation.transform({
                    decode: ({ _tag, subject, reason, values, message, recoverySuggestion, cause }) =>
                        AutomationError.of(
                            Option.match(_tag === AutomationError.#tag ? Record.get(ACTIONABLE_BY_REASON, reason) : Option.none(), {
                                onSome: (matched) => ({ _tag: matched }),
                                onNone: () => ({ _tag: 'Reported', code: reason, ...(_tag === AutomationError.#tag ? {} : { module: _tag }) }),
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
                        _tag: reason._tag === 'Reported' && reason.module !== undefined ? reason.module : AutomationError.#tag,
                        subject,
                        reason: reason._tag === 'Reported' ? reason.code : String.uncapitalize(reason._tag),
                        values,
                        message,
                        ...(recoverySuggestion === undefined ? {} : { recoverySuggestion }),
                        ...(causeSchema !== undefined && cause !== undefined ? { cause: normalizeCause(cause, causeDepth) } : {}),
                    }),
                }),
            ),
        );
    static readonly #makeForeign = (causeSchema?: CauseSchema, causeDepth = 1) =>
        Schema.Unknown.pipe(
            Schema.refine((input): input is unknown => !(Predicate.isObject(input) && Record.has(input, '_tag')), { expected: 'foreign error without _tag' }),
            Schema.decodeTo(
                Schema.Struct({
                    name: Schema.String,
                    message: Schema.String,
                    recoverySuggestion: Schema.optionalKey(Schema.String),
                    cause: (causeSchema ?? Schema.Never).pipe(Schema.optionalKey),
                }),
            ),
            Schema.decodeTo(
                Schema.instanceOf(ForeignError),
                SchemaTransformation.transform({
                    decode: ForeignError.of,
                    encode: ({ domain, message, recoverySuggestion, cause }) => ({
                        name: domain,
                        message,
                        ...(recoverySuggestion === undefined ? {} : { recoverySuggestion }),
                        ...(causeSchema !== undefined && cause !== undefined ? { cause: normalizeCause(cause, causeDepth) } : {}),
                    }),
                }),
            ),
        );
    static readonly #searchLeaf: Schema.Codec<SearchError, unknown> = Schema.Unknown.pipe(
        Schema.refine((input): input is unknown => !(Predicate.isObject(input) && Record.has(input, 'cause')), { expected: 'search error leaf without cause' }),
        Schema.decodeTo(SearchError),
    );
    static readonly #causeLeaf: CauseSchema = Schema.Union([AutomationError.#searchLeaf, AutomationError.#makeStated(), AutomationError.#makeForeign()]);
    static readonly #causeNode: CauseSchema = Schema.Union([AutomationError.#searchLeaf, AutomationError.#makeStated(AutomationError.#causeLeaf, 2), AutomationError.#makeForeign(AutomationError.#causeLeaf, 2)]);
    static readonly Stated = AutomationError.#makeStated(AutomationError.#causeNode, 1);
    static readonly Foreign = AutomationError.#makeForeign(AutomationError.#causeNode, 1);
    static readonly ForeignError = ForeignError;
    static readonly Thrown: CauseSchema = Schema.Union([AutomationError.#searchLeaf, AutomationError.Stated, AutomationError.Foreign]);
    static readonly Result = <A extends Schema.Top>(value: A): Schema.Codec<Result.Result<A['Type'], CauseValue>, unknown, A['DecodingServices'], A['EncodingServices']> & { readonly success: A } => {
        const result = Schema.toType(Schema.Result(value, AutomationError.Thrown));
        return Object.assign(
            Schema.Union([
                Schema.Unknown.pipe(
                    Schema.refine(isErrorEnvelope, { expected: 'single-key $error envelope' }),
                    Schema.decodeTo(Schema.Struct({ $error: AutomationError.Thrown })),
                    Schema.decodeTo(result, {
                        decode: SchemaGetter.transform(({ $error }) => Result.fail($error)),
                        encode: SchemaGetter.transformEffect((held, options) => Result.match(held, { onFailure: ($error) => Effect.succeed({ $error }), onSuccess: () => Effect.fail(new SchemaIssue.InvalidValue({ message: 'failure result' }, held, options)) })),
                    }),
                ),
                Schema.toEncoded(value).pipe(
                    Schema.refine((candidate): candidate is A['Encoded'] => !isErrorEnvelope(candidate), { expected: 'non-$error encoded value' }),
                    Schema.decodeTo(value),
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

const isErrorEnvelope = (input: unknown): input is { readonly $error: unknown } => Predicate.isObject(input) && Record.keys(input).length === 1 && Record.has(input, '$error');

const readErrorText = (value: unknown) => (Predicate.isString(value) ? value : Formatter.format(value));

const attachCause = <E extends Error>(error: E, cause: unknown): E => (cause === undefined ? error : Object.defineProperty(error, 'cause', { value: cause, configurable: true, writable: true }));

const normalizeCause = (cause: unknown, depth: number): CauseValue =>
    Match.value(cause).pipe(
        Match.when(Schema.is(AutomationError), (error) => error),
        Match.when(Schema.is(SearchError), (error) => error),
        Match.when(Schema.is(ForeignError), (error) => error),
        Match.when(Error.isError, (error) => {
            const recoverySuggestion = 'recoverySuggestion' in error && Predicate.isString(error.recoverySuggestion) ? error.recoverySuggestion : undefined;
            return ForeignError.of({
                name: readErrorText(error.name),
                message: readErrorText(error.message),
                ...(recoverySuggestion === undefined ? {} : { recoverySuggestion }),
                ...(depth < 2 && error.cause !== undefined ? { cause: normalizeCause(error.cause, depth + 1) } : {}),
            });
        }),
        Match.orElse((defect) => ForeignError.of({ name: 'Defect', message: Formatter.format(defect) })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationError, type ForeignError };
