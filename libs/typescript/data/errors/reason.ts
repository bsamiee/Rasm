import { Array, ByteSize, Duration, ErrorReporter, Formatter, Function, flow, type LogLevel, Match, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type AttributePrimitive = string | number | boolean;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isArray = (value: unknown): value is readonly unknown[] => Array.isArray(value);

const renderValue = (value: unknown, describe: typeof ReasonError.describe): Option.Option<string> =>
    Match.value(describe(value)).pipe(
        Match.when(Predicate.isString, Option.liftPredicate(String.isNonEmpty)),
        Match.orElse(() =>
            Match.value(value).pipe(
                Match.when(Predicate.isNullish, () => Option.none()),
                Match.when(Duration.isDuration, flow(Duration.format, Option.some)),
                Match.when(ByteSize.isByteSize, (bytes) => Option.some(ByteSize.format(bytes))),
                Match.when(Option.isOption, (option) => Option.flatMap(option, (inner) => renderValue(inner, describe))),
                Match.when(isArray, (items) => Option.liftPredicate(Array.filterMap(items, (item) => Result.fromOption(renderValue(item, describe), Function.constVoid)).join(', '), String.isNonEmpty)),
                Match.when(Predicate.isString, Option.liftPredicate(String.isNonEmpty)),
                Match.when(Predicate.or(Predicate.isNumber, Predicate.or(Predicate.isBoolean, Predicate.isBigInt)), (primitive) => Option.some(`${primitive}`)),
                Match.orElse((other) => Option.liftPredicate(Formatter.format(other), String.isNonEmpty)),
            ),
        ),
    );

const toPrimitiveAttribute = (value: unknown): Option.Option<AttributePrimitive> =>
    Match.value(value).pipe(
        Match.when(Duration.isDuration, flow(Duration.format, Option.some)),
        Match.when(ByteSize.isByteSize, (bytes) => Option.some(ByteSize.format(bytes))),
        Match.when(Option.isOption, (option) => Option.flatMap(option, toPrimitiveAttribute)),
        Match.when(Predicate.or(Predicate.isString, Predicate.or(Predicate.isNumber, Predicate.isBoolean)), (primitive) => Option.some(primitive)),
        Match.orElse(() => Option.none()),
    );

// --- [ERRORS] --------------------------------------------------------------------------

class ReasonError extends Schema.Error<ReasonError, { readonly brand: unique symbol }>('ReasonError')({
    reason: Schema.Struct({ _tag: Schema.String }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static tagged<Self>() {
        return <const Tag extends string, const Cases extends Record.ReadonlyRecord<string, Schema.Struct.Fields>>(tag: Tag, cases: Cases) =>
            ReasonError.extend<
                Self,
                Pick<typeof ReasonError, 'describe'> & {
                    readonly of: (reason: ReturnType<typeof Schema.TaggedUnion<Cases>>['Type'], subject: string, cause?: unknown) => Self;
                    readonly from: (reason: ReturnType<typeof Schema.TaggedUnion<Cases>>['Type'], subject: string) => (cause?: unknown) => Self;
                }
            >(tag)({ _tag: Schema.tag(tag), reason: Schema.TaggedUnion(cases) });
    }

    static of(reason: ReasonError['reason'], subject: string, cause?: unknown): ReasonError {
        return this.make({ reason, subject, ...(cause !== undefined && { cause }), message: ReasonError.format(reason, subject, this.describe) });
    }

    static from(reason: ReasonError['reason'], subject: string) {
        return (cause?: unknown): ReasonError => this.of(reason, subject, cause);
    }

    // --- [FORMATTING]

    static describe(_value: unknown): string | undefined {
        return undefined;
    }

    static format(reason: ReasonError['reason'], subject: string, describe = ReasonError.describe): string {
        const summary = `${subject}: ${String.noCase(reason._tag)}`;
        const entries = Array.filterMap(Record.toEntries<string, unknown>(Struct.omit(reason, ['_tag'])), ([field, value]) =>
            renderValue(value, describe).pipe(
                Option.map((text) => [field, text] as const),
                Result.fromOption(Function.constVoid),
            ),
        );
        return Array.matchLeft(entries, {
            onEmpty: () => summary,
            onNonEmpty: ([, first], rest) => (Array.isReadonlyArrayEmpty(rest) ? `${summary} (${first})` : `${summary} (${entries.map(([field, text]) => `${String.noCase(field)} ${text}`).join(', ')})`),
        });
    }

    // --- [REPORTING]

    static attributes(error: Pick<ReasonError, 'reason'> & Partial<Pick<ReasonError, 'subject'>>): Record.ReadonlyRecord<string, AttributePrimitive | readonly AttributePrimitive[]> {
        return {
            ...Record.fromEntries(
                Array.filterMap(Record.toEntries<string, unknown>(Struct.omit(error.reason, ['_tag'])), ([field, value]) => {
                    const entry = (attribute: AttributePrimitive | readonly AttributePrimitive[]) => [field, attribute] as const;
                    return Result.fromOption(isArray(value) ? Option.map(Option.all(value.map(toPrimitiveAttribute)), entry) : Option.map(toPrimitiveAttribute(value), entry), Function.constVoid);
                }),
            ),
            ...Struct.pick(error, ['subject']),
            reason: error.reason._tag,
        };
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return 'Error';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReasonError };
