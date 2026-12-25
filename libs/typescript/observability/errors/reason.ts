import { Array, ByteSize, Duration, ErrorReporter, Filter, Formatter, Function, flow, type LogLevel, Match, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Attribute = string | number | boolean;
type Reason<Cases extends Record.ReadonlyRecord<string, Schema.Struct.Fields>> = ReturnType<typeof Schema.TaggedUnion<Cases>>['Type'];
type Shared<Fields extends Schema.Struct.Fields, Before extends readonly unknown[]> = object extends Schema.Struct.MakeIn<Fields> ? readonly [...Partial<Before>, fields?: Schema.Struct.MakeIn<Fields>] : readonly [...Before, fields: Schema.Struct.MakeIn<Fields>];

class ReasonError extends Schema.Error<ReasonError, { readonly brand: unique symbol }>('ReasonError')({ reason: Schema.Struct({ _tag: Schema.String }), subject: Schema.String, cause: Schema.optionalKey(Schema.Defect()), message: Schema.String }) {
    declare protected readonly ['constructor']: typeof ReasonError;
    static readonly severity: Partial<Record.ReadonlyRecord<string, LogLevel.Severity>> = {};
    static readonly describe: (value: unknown) => string | undefined = Function.constUndefined;

    static tagged<Self>() {
        return <const Tag extends string, const Cases extends Record.ReadonlyRecord<string, Schema.Struct.Fields>, const Fields extends Schema.Struct.Fields = Record.ReadonlyRecord<never, never>>(
            tag: Tag,
            cases: Cases,
            { severity = {}, describe = ReasonError.describe, fields }: { readonly severity?: { readonly [K in keyof Cases]?: LogLevel.Severity }; readonly describe?: typeof ReasonError.describe; readonly fields?: Fields } = {},
        ) => {
            const own = { _tag: Schema.tag(tag), reason: Schema.TaggedUnion(cases) };
            const Tagged = ReasonError.extend<
                Self,
                Pick<typeof ReasonError, 'format'> & { readonly of: (reason: Reason<Cases>, subject: string, ...rest: Shared<Fields, readonly [cause: unknown]>) => Self; readonly from: (reason: Reason<Cases>, subject: string, ...rest: Shared<Fields, readonly []>) => (cause?: unknown) => Self }
            >(tag)(Object.assign(own, fields));
            return Object.assign(Tagged, { severity, describe });
        };
    }

    static of(reason: ReasonError['reason'], subject: string, cause?: unknown, fields: object = {}): ReasonError {
        return this.make({ ...fields, reason, subject, ...(cause !== undefined && { cause }), message: this.format(reason, subject, this.describe, fields) });
    }

    static from(reason: ReasonError['reason'], subject: string, fields: object = {}) {
        return (cause?: unknown): ReasonError => this.of(reason, subject, cause, fields);
    }

    // --- [FORMATTING]

    static format(reason: ReasonError['reason'], subject: string, describe = ReasonError.describe, fields: object = {}): string {
        const summary = `${subject}: ${String.noCase(reason._tag)}`;
        const entries = Record.toEntries<string, unknown>({ ...Struct.omit(reason, ['_tag']), ...fields })
            .map(([field, value]) => [field, render(value, describe)] as const)
            .filter(([, text]) => String.isNonEmpty(text));
        return Array.matchLeft(entries, { onEmpty: () => summary, onNonEmpty: ([, first], rest) => (Array.isReadonlyArrayEmpty(rest) ? `${summary} (${first})` : `${summary} (${entries.map(([field, text]) => `${String.noCase(field)} ${text}`).join(', ')})`) });
    }

    // --- [REPORTING]

    static attributes({ reason, ...shared }: Pick<ReasonError, 'reason'> & Partial<Pick<ReasonError, 'subject' | 'cause' | 'message'>>): Record.ReadonlyRecord<string, Attribute | readonly Attribute[]> {
        const described = (value: unknown) => scalar(value, this.describe);
        return {
            ...Record.filterMap(
                Struct.omit<Record.ReadonlyRecord<string, unknown>, readonly string[]>({ ...reason, ...shared }, ['_tag', 'cause', 'message']),
                Filter.fromPredicateOption((value: unknown): Option.Option<Attribute | readonly Attribute[]> => (isArray(value) ? Option.all(value.map(described)) : described(value))),
            ),
            reason: reason._tag,
        };
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.constructor.severity[this.reason._tag] ?? 'Error';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return this.constructor.attributes(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isArray = (value: unknown): value is readonly unknown[] => Array.isArray(value);
const scalar = (value: unknown, describe: typeof ReasonError.describe): Option.Option<Attribute> =>
    Option.orElse(Option.fromUndefinedOr<Attribute | undefined>(describe(value)), () =>
        Match.value(value).pipe(
            Match.when(Option.isOption, (held) => Option.flatMap(held, (inner) => scalar(inner, describe))),
            Match.when(Duration.isDuration, flow(Duration.format, Option.some<Attribute>)),
            Match.when(ByteSize.isByteSize, (size) => Option.some<Attribute>(ByteSize.format(size))),
            Match.when(Predicate.isBigInt, (count) => Option.some<Attribute>(`${count}`)),
            Match.whenOr(Predicate.isString, Predicate.isNumber, Predicate.isBoolean, (primitive) => Option.some<Attribute>(primitive)),
            Match.orElse(Option.none<Attribute>),
        ),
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
        Match.orElse((other) => `${Option.getOrElse(scalar(other, describe), () => Formatter.format(other))}`),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReasonError };
