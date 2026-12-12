import { ReasonError } from '@rasm/errors/reason';
import { SearchError } from '@rasm/search/errors';
import { Array, ErrorReporter, Formatter, Function, flow, type LogLevel, Match, Option, Predicate, Record, Result, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type CauseValue = SearchError | AutomationError | ForeignError;
type CauseSchema = Schema.Codec<CauseValue, unknown>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACTIONABLE = {
    NotOpen: 'Info',
    Absent: 'Info',
    Undelivered: 'Warn',
    NoChangeSeen: 'Info',
    UnansweredMayHaveRun: 'Warn',
    NoBackingStore: 'Warn',
    FrontElsewhere: 'Warn',
    AlreadyRunning: 'Info',
    Cancelled: 'Info',
    Ended: 'Error',
} as const satisfies Record<string, LogLevel.Severity>;
const ACTIONABLE_BY_REASON: Record<string, keyof typeof ACTIONABLE> = Record.mapEntries(ACTIONABLE, (_, tag) => [String.uncapitalize(tag), tag]);

// --- [MODELS] --------------------------------------------------------------------------

const Reason = Schema.TaggedUnion({ ...Record.map(ACTIONABLE, () => ({})), Reported: { code: Schema.String, module: Schema.optionalKey(Schema.String) } });

// --- [ERRORS] --------------------------------------------------------------------------

class ForeignError extends Schema.Error<ForeignError, { readonly brand: unique symbol }>('ForeignError')({
    domain: Schema.String,
    message: Schema.String,
    recoverySuggestion: Schema.optionalKey(Schema.String),
    cause: Schema.optionalKey(Schema.Never).pipe(Schema.decodeTo(Schema.optionalKey(Schema.Unknown), { decode: SchemaGetter.passthroughSubtype(), encode: SchemaGetter.omit() })),
}) {
    static readonly of = ({ name, ...fields }: Pick<ForeignError, 'name' | 'message' | 'recoverySuggestion' | 'cause'>): ForeignError => ForeignError.make({ domain: name, ...fields });

    override get name(): string {
        return this.domain;
    }
}

class AutomationError extends Schema.TaggedError<AutomationError, { readonly brand: unique symbol }>()('AutomationError', {
    reason: Reason.check(Schema.makeFilter(Reason.matchOrElse({ Reported: ({ code, module }) => (module === undefined ? !Record.has(ACTIONABLE_BY_REASON, code) : module !== 'AutomationError') }, Function.constTrue), { expected: 'non-colliding AutomationError reason' })),
    subject: Schema.String,
    message: Schema.String,
    ...Struct.pick(ForeignError.fields, ['recoverySuggestion', 'cause']),
    values: Schema.Array(Schema.String),
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (
        reason: AutomationError['reason'],
        subject: string,
        { values = [], message = [subject, String.noCase(reason._tag === 'Reported' ? reason.code : reason._tag), ...Array.match(values, { onEmpty: Array.empty, onNonEmpty: (all) => [all.join(', ')] })].join(' '), ...rest }: Partial<Pick<AutomationError, 'values' | 'message' | 'recoverySuggestion' | 'cause'>> = {},
    ): AutomationError => AutomationError.make({ reason, subject, values, message, ...rest });
    static readonly normalize = (cause: unknown): CauseValue =>
        Match.value(cause).pipe(
            Match.when(Schema.is(AutomationError.Thrown), (error) => error),
            Match.when(Predicate.isError, (error) =>
                ForeignError.of({
                    ...Record.map({ name: error.name, message: error.message }, (text: unknown) => (Predicate.isString(text) ? text : Formatter.format(text))),
                    ...('recoverySuggestion' in error && Predicate.isString(error.recoverySuggestion) ? { recoverySuggestion: error.recoverySuggestion } : {}),
                    ...('cause' in error ? { cause: error.cause } : {}),
                }),
            ),
            Match.orElse((defect) => ForeignError.of({ name: 'Defect', message: Formatter.format(defect) })),
        );

    // --- [SCHEMAS]

    static readonly #searchLeaf: Schema.Codec<SearchError, unknown> = Schema.Unknown.check(Schema.makeFilter(Predicate.not(Predicate.hasProperty('cause')), { expected: 'search error leaf without cause' })).pipe(Schema.decodeTo(SearchError));
    static readonly #wire = (below?: CauseSchema) => {
        const cause = UndefinedOr.match(below, {
            onUndefined: () => ForeignError.fields.cause,
            onDefined: (thrown) =>
                Schema.optionalKey(thrown).pipe(
                    Schema.decodeTo(Schema.optionalKey(Schema.Unknown), {
                        decode: SchemaGetter.passthroughSubtype(),
                        encode: SchemaGetter.transformOptional(flow(Option.filter(Predicate.isNotUndefined), Option.map(AutomationError.normalize))),
                    }),
                ),
        });
        const Stated = Schema.Struct({
            ...AutomationError.fields,
            _tag: Schema.String.check(Schema.makeFilter((tag) => tag !== SearchError.identifier, { expected: 'non-SearchError module tag' })),
            reason: Schema.String,
            cause,
        }).pipe(
            Schema.decodeTo(Schema.instanceOf(AutomationError), {
                decode: SchemaGetter.transform(({ _tag, reason, ...fields }) =>
                    AutomationError.make({
                        ...fields,
                        reason: _tag === AutomationError.identifier ? Option.match(Record.get(ACTIONABLE_BY_REASON, reason), { onNone: () => ({ _tag: 'Reported', code: reason }), onSome: (known) => ({ _tag: known }) }) : { _tag: 'Reported', code: reason, module: _tag },
                    }),
                ),
                encode: SchemaGetter.transform((error) => ({
                    ...Struct.pick(error, ['subject', 'values', 'recoverySuggestion']),
                    message: error.message,
                    cause: error.cause,
                    ...AutomationError.fields.reason.matchOrElse(error.reason, { Reported: ({ code, module = AutomationError.identifier }) => ({ _tag: module, reason: code }) }, ({ _tag }) => ({ _tag: AutomationError.identifier, reason: String.uncapitalize(_tag) })),
                })),
            }),
        );
        const Foreign = Schema.Unknown.check(Schema.makeFilter(Predicate.not(Predicate.hasProperty('_tag')), { expected: 'foreign error without _tag' })).pipe(
            Schema.decodeTo(Schema.Struct({ ...Struct.renameKeys(ForeignError.fields, { domain: 'name' }), cause })),
            Schema.decodeTo(Schema.instanceOf(ForeignError), {
                decode: SchemaGetter.transform(ForeignError.of),
                encode: SchemaGetter.transform((error) => ({ ...Struct.pick(error, ['recoverySuggestion']), name: error.domain, message: error.message, cause: error.cause })),
            }),
        );
        return { Stated, Foreign, Thrown: Schema.Union([AutomationError.#searchLeaf, Stated, Foreign]) };
    };
    static readonly #root = AutomationError.#wire(AutomationError.#wire(AutomationError.#wire().Thrown).Thrown);
    static readonly Stated = AutomationError.#root.Stated;
    static readonly Foreign = AutomationError.#root.Foreign;
    static readonly ForeignError = ForeignError;
    static readonly Thrown: CauseSchema = AutomationError.#root.Thrown;
    static readonly Result = <A extends Schema.Top>(value: A): Schema.Codec<Result.Result<A['Type'], CauseValue>, unknown, A['DecodingServices'], A['EncodingServices']> & { readonly success: A } =>
        Object.assign(
            Schema.Union([
                Schema.Unknown.pipe(
                    Schema.refine(isErrorEnvelope, { expected: 'single-key $error envelope' }),
                    Schema.decodeTo(Schema.Struct({ $error: AutomationError.Thrown })),
                    Schema.decodeTo(Schema.toType(Schema.Result(Schema.Never, AutomationError.Thrown)), {
                        decode: SchemaGetter.transform(({ $error }) => Result.fail($error)),
                        encode: SchemaGetter.transform((failed) => ({ $error: Result.merge(failed) })),
                    }),
                ),
                Schema.toEncoded(value).pipe(
                    Schema.refine((candidate): candidate is A['Encoded'] => !isErrorEnvelope(candidate), { expected: 'non-$error encoded value' }),
                    Schema.decodeTo(value),
                    Schema.decodeTo(Schema.toType(Schema.Result(value, Schema.Never)), { decode: SchemaGetter.transform(Result.succeed), encode: SchemaGetter.transform(Result.merge) }),
                ),
            ]),
            { success: value },
        );

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'Reported' ? 'Warn' : ACTIONABLE[this.reason._tag];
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationError, type ForeignError };
