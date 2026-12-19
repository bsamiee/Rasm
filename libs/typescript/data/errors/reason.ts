import { Array, ByteSize, Duration, ErrorReporter, Filter, Formatter, flow, type LogLevel, Match, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type AttributePrimitive = string | number | boolean;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isArray = (value: unknown): value is readonly unknown[] => Array.isArray(value);

const nonEmpty = Option.liftPredicate(String.isNonEmpty);
const renderValue: (value: unknown, describe: typeof ReasonError.describe) => Option.Option<string> = Match.fn((value: unknown, describe: typeof ReasonError.describe) => ({ value, description: describe(value) })).pipe(
    Match.when({ description: Predicate.isString }, ({ description }) => nonEmpty(description)),
    Match.when({ value: Predicate.isNullish }, Option.none<string>),
    Match.when({ value: Duration.isDuration }, ({ value }) => value.pipe(Duration.format, Option.some)),
    Match.when({ value: ByteSize.isByteSize }, ({ value }) => Option.some(ByteSize.format(value))),
    Match.when({ value: Option.isOption }, ({ value }, _input, describe) => Option.flatMap(value, (inner) => renderValue(inner, describe))),
    Match.when({ value: isArray }, ({ value }, _input, describe) =>
        nonEmpty(
            Array.filterMap(
                value,
                Filter.fromPredicateOption((item) => renderValue(item, describe)),
            ).join(', '),
        ),
    ),
    Match.when({ value: Predicate.isString }, ({ value }) => nonEmpty(value)),
    Match.when({ value: Predicate.or(Predicate.isNumber, Predicate.or(Predicate.isBoolean, Predicate.isBigInt)) }, ({ value }) => Option.some(`${value}`)),
    Match.orElse(({ value }) => nonEmpty(Formatter.format(value))),
);

const toPrimitiveAttribute: (value: unknown) => Option.Option<AttributePrimitive> = Match.type<unknown>().pipe(
    Match.when(Duration.isDuration, flow(Duration.format, Option.some)),
    Match.when(ByteSize.isByteSize, (bytes) => Option.some(ByteSize.format(bytes))),
    Match.when(Option.isOption, (option) => Option.flatMap(option, toPrimitiveAttribute)),
    Match.when(Predicate.or(Predicate.isString, Predicate.or(Predicate.isNumber, Predicate.isBoolean)), (primitive) => Option.some(primitive)),
    Match.orElse(Option.none<AttributePrimitive>),
);

// --- [ERRORS] --------------------------------------------------------------------------

class ReasonError extends Schema.Error<ReasonError, { readonly brand: unique symbol }>('ReasonError')({ reason: Schema.Struct({ _tag: Schema.String }), subject: Schema.String, cause: Schema.optionalKey(Schema.Defect()), message: Schema.String }) {
    // --- [CONSTRUCTORS]

    static tagged<Self>() {
        return <const Tag extends string, const Cases extends Record.ReadonlyRecord<string, Schema.Struct.Fields>>(tag: Tag, cases: Cases) =>
            ReasonError.extend<
                Self,
                Pick<typeof ReasonError, 'describe'> & { readonly of: (reason: ReturnType<typeof Schema.TaggedUnion<Cases>>['Type'], subject: string, cause?: unknown) => Self; readonly from: (reason: ReturnType<typeof Schema.TaggedUnion<Cases>>['Type'], subject: string) => (cause?: unknown) => Self }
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
        const entries = Array.filterMap(
            Record.toEntries<string, unknown>(Struct.omit(reason, ['_tag'])),
            Filter.fromPredicateOption(([field, value]) => Option.map(renderValue(value, describe), (text) => [field, text] as const)),
        );
        return Array.matchLeft(entries, { onEmpty: () => summary, onNonEmpty: ([, first], rest) => (Array.isReadonlyArrayEmpty(rest) ? `${summary} (${first})` : `${summary} (${entries.map(([field, text]) => `${String.noCase(field)} ${text}`).join(', ')})`) });
    }

    // --- [REPORTING]

    static attributes(error: Pick<ReasonError, 'reason'> & Partial<Pick<ReasonError, 'subject'>>): Record.ReadonlyRecord<string, AttributePrimitive | readonly AttributePrimitive[]> {
        return {
            ...Record.filterMap(
                Struct.omit(error.reason, ['_tag']),
                Filter.fromPredicateOption((value: unknown): Option.Option<AttributePrimitive | readonly AttributePrimitive[]> => (isArray(value) ? Option.all(value.map(toPrimitiveAttribute)) : toPrimitiveAttribute(value))),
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
