import { Array, ByteSize, Duration, ErrorReporter, Filter, Formatter, Function, flow, type LogLevel, Match, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Attribute = string | number | boolean;

class ReasonError extends Schema.Error<ReasonError, { readonly brand: unique symbol }>('ReasonError')({ reason: Schema.Struct({ _tag: Schema.String }), subject: Schema.String, cause: Schema.optionalKey(Schema.Defect()), message: Schema.String }) {
    declare protected readonly ['constructor']: typeof ReasonError;
    static readonly severity: Partial<Record.ReadonlyRecord<string, LogLevel.Severity>> = {};
    static readonly describe: (value: unknown) => string | undefined = Function.constUndefined;

    static tagged<Self>() {
        return <const Tag extends string, const Cases extends Record.ReadonlyRecord<string, Schema.Struct.Fields>>(
            tag: Tag,
            cases: Cases,
            { severity = {}, describe = ReasonError.describe }: { readonly severity?: { readonly [K in keyof Cases]?: LogLevel.Severity }; readonly describe?: typeof ReasonError.describe } = {},
        ) =>
            Object.assign(
                ReasonError.extend<Self, { readonly of: (reason: ReturnType<typeof Schema.TaggedUnion<Cases>>['Type'], subject: string, cause?: unknown) => Self; readonly from: (reason: ReturnType<typeof Schema.TaggedUnion<Cases>>['Type'], subject: string) => (cause?: unknown) => Self }>(tag)({
                    _tag: Schema.tag(tag),
                    reason: Schema.TaggedUnion(cases),
                }),
                { severity, describe },
            );
    }

    static of(reason: ReasonError['reason'], subject: string, cause?: unknown): ReasonError {
        return this.make({ reason, subject, ...(cause !== undefined && { cause }), message: ReasonError.format(reason, subject, this.describe) });
    }

    static from(reason: ReasonError['reason'], subject: string) {
        return (cause?: unknown): ReasonError => this.of(reason, subject, cause);
    }

    // --- [FORMATTING]

    static format(reason: ReasonError['reason'], subject: string, describe = ReasonError.describe): string {
        const summary = `${subject}: ${String.noCase(reason._tag)}`;
        const entries = Record.toEntries<string, unknown>(Struct.omit(reason, ['_tag']))
            .map(([field, value]) => [field, render(value, describe)] as const)
            .filter(([, text]) => String.isNonEmpty(text));
        return Array.matchLeft(entries, { onEmpty: () => summary, onNonEmpty: ([, first], rest) => (Array.isReadonlyArrayEmpty(rest) ? `${summary} (${first})` : `${summary} (${entries.map(([field, text]) => `${String.noCase(field)} ${text}`).join(', ')})`) });
    }

    // --- [REPORTING]

    static attributes(error: Pick<ReasonError, 'reason'> & Partial<Pick<ReasonError, 'subject'>>): Record.ReadonlyRecord<string, Attribute | readonly Attribute[]> {
        return {
            ...Record.filterMap(
                Struct.omit(error.reason, ['_tag']),
                Filter.fromPredicateOption((value: unknown): Option.Option<Attribute | readonly Attribute[]> => (isArray(value) ? Option.all(value.map(scalar)) : scalar(value))),
            ),
            ...Struct.pick(error, ['subject']),
            reason: error.reason._tag,
        };
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.constructor.severity[this.reason._tag] ?? 'Error';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isArray = (value: unknown): value is readonly unknown[] => Array.isArray(value);
const scalar: (value: unknown) => Option.Option<Attribute> = Match.type<unknown>().pipe(
    Match.when(Option.isOption, (held) => Option.flatMap(held, scalar)),
    Match.when(Duration.isDuration, flow(Duration.format, Option.some<Attribute>)),
    Match.when(ByteSize.isByteSize, (size) => Option.some<Attribute>(ByteSize.format(size))),
    Match.whenOr(Predicate.isString, Predicate.isNumber, Predicate.isBoolean, (primitive) => Option.some<Attribute>(primitive)),
    Match.orElse(Option.none<Attribute>),
);
const render = (value: unknown, describe: typeof ReasonError.describe): string =>
    describe(value) ??
    Match.value(value).pipe(
        Match.when(Predicate.isNullish, () => ''),
        Match.when(Option.isOption, (held) => Option.match(held, { onNone: () => '', onSome: (inner) => render(inner, describe) })),
        Match.when(isArray, (items) =>
            items
                .map((item) => render(item, describe))
                .filter(String.isNonEmpty)
                .join(', '),
        ),
        Match.orElse((other) => `${Option.getOrElse(scalar(other), () => Formatter.format(other))}`),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReasonError };
