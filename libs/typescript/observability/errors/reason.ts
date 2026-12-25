import { Array, ByteSize, Duration, ErrorReporter, Formatter, Function, type LogLevel, Match, Option, Predicate, Record, Schema, String, Struct } from 'effect';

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
            { fields, ...rules }: { readonly severity?: { readonly [K in keyof Cases]?: LogLevel.Severity }; readonly describe?: typeof ReasonError.describe; readonly fields?: Fields } = {},
        ) =>
            Object.assign(
                ReasonError.extend<
                    Self,
                    Pick<typeof ReasonError, 'format'> & { readonly of: (reason: Reason<Cases>, subject: string, ...rest: Shared<Fields, readonly [cause: unknown]>) => Self; readonly from: (reason: Reason<Cases>, subject: string, ...rest: Shared<Fields, readonly []>) => (cause?: unknown) => Self }
                >(tag)(Object.assign(Schema.TaggedStruct(tag, { reason: Schema.TaggedUnion(cases) }).fields, fields)),
                rules,
            );
    }

    static of(reason: ReasonError['reason'], subject: string, cause?: unknown, fields: object = {}): ReasonError {
        return this.make({ ...fields, reason, subject, ...(cause !== undefined && { cause }), message: this.format(reason, subject, fields) });
    }

    static from(reason: ReasonError['reason'], subject: string, fields: object = {}) {
        return (cause?: unknown): ReasonError => this.of(reason, subject, cause, fields);
    }

    // --- [FORMATTING]

    static format({ _tag, ...reasonFields }: ReasonError['reason'], subject: string, fields: object = {}): string {
        const texts = Record.toEntries(plainFields({ ...reasonFields, ...fields }, this.describe))
            .map(
                ([field, value]) =>
                    [
                        String.noCase(field),
                        Array.ensure(value)
                            .filter((part) => part !== '')
                            .join(', '),
                    ] as const,
            )
            .filter(([, text]) => String.isNonEmpty(text));
        const details = texts.map((entry) => (texts.length > 1 ? entry.join(' ') : entry[1])).join(', ');
        return `${subject}: ${String.noCase(_tag)}${String.isNonEmpty(details) ? ` (${details})` : ''}`;
    }

    // --- [REPORTING]

    static attributes({ reason, ...shared }: Pick<ReasonError, 'reason'>): Record.ReadonlyRecord<string, Attribute | readonly Attribute[]> {
        return { ...plainFields(Struct.omit<Record.ReadonlyRecord<string, unknown>, readonly string[]>({ ...reason, ...shared }, ['_tag', 'cause']), this.describe), reason: reason._tag };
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

const plain = (value: unknown, describe: typeof ReasonError.describe): Option.Option<Attribute | readonly Attribute[]> =>
    Match.value(describe(value) ?? value).pipe(
        Match.when(Predicate.isNullish, Option.none<Attribute>),
        Match.when(
            Option.isOption,
            Option.flatMap((present) => plain(present, describe)),
        ),
        Match.when(
            (candidate: unknown) => Array.isArray(candidate),
            (items) => Option.some(items.flatMap((item) => Option.toArray(plain(item, describe)).flat())),
        ),
        Match.when(Duration.isDuration, (span) => Option.some(Duration.format(span))),
        Match.when(ByteSize.isByteSize, (size) => Option.some(ByteSize.format(size))),
        Match.when(Predicate.isBigInt, (count) => Option.some(`${count}`)),
        Match.whenOr(Predicate.isString, Predicate.isNumber, Predicate.isBoolean, (scalar) => Option.some(scalar)),
        Match.orElse((other) => Option.some(Formatter.format(other))),
    );
const plainFields = (fields: object, describe: typeof ReasonError.describe) => Record.getSomes(Record.map<string, unknown, ReturnType<typeof plain>>({ ...fields }, (value) => plain(value, describe)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReasonError };
