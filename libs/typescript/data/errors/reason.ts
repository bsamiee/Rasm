import { Array, ByteSize, Duration, Formatter, flow, Match, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Reason = { readonly _tag: string; readonly [k: string]: unknown };
type AttributePrimitive = string | number | boolean;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isArray = (value: unknown): value is readonly unknown[] => Array.isArray(value);

const renderValue = (value: unknown, formatValue?: (value: unknown) => string | undefined): Option.Option<string> =>
    Match.value(formatValue?.(value)).pipe(
        Match.when(Predicate.isString, Option.liftPredicate(String.isNonEmpty)),
        Match.orElse(() =>
            Match.value(value).pipe(
                Match.when(Predicate.isNullish, () => Option.none()),
                Match.when(Duration.isDuration, flow(Duration.format, Option.some)),
                Match.when(ByteSize.isByteSize, (bytes) => Option.some(ByteSize.format(bytes))),
                Match.when(Option.isOption, (option) => Option.flatMap(option, (inner) => renderValue(inner, formatValue))),
                Match.when(isArray, (items) => Option.liftPredicate(Array.getSomes(items.map((item) => renderValue(item, formatValue))).join(', '), String.isNonEmpty)),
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

const ReasonError = {
    fields: <const Cases extends Record<string, Schema.Struct.Fields>>(cases: Cases) => ({
        reason: Schema.TaggedUnion(cases),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    }),
    schemaFields: <const Cases extends Record<string, Schema.Struct.Fields>>(cases: Cases) => ({
        reason: Schema.TaggedUnion(cases),
        subject: Schema.String,
        message: Schema.String,
    }),
    format: (reason: Reason, subject: string, formatValue?: (value: unknown) => string | undefined): string => {
        const summary = `${subject}: ${String.noCase(reason._tag)}`;
        const entries = Array.getSomes(Record.toEntries(Struct.omit(reason, ['_tag'])).map(([field, value]) => Option.map(renderValue(value, formatValue), (text) => [field, text] as const)));
        return Array.matchLeft(entries, {
            onEmpty: () => summary,
            onNonEmpty: ([, first], rest) => (Array.isReadonlyArrayEmpty(rest) ? `${summary} (${first})` : `${summary} (${entries.map(([field, text]) => `${String.noCase(field)} ${text}`).join(', ')})`),
        });
    },
    input: <R extends { readonly _tag: string }>(reason: R, subject: string, ...options: readonly [cause?: unknown, formatValue?: (value: unknown) => string | undefined]) => ({
        reason,
        subject,
        ...(options[0] === undefined ? {} : { cause: options[0] }),
        message: ReasonError.format(reason, subject, options[1]),
    }),
    schemaInput: <R extends { readonly _tag: string }>(reason: R, subject: string, formatValue?: (value: unknown) => string | undefined) => ({
        reason,
        subject,
        message: ReasonError.format(reason, subject, formatValue),
    }),
    attributes: (error: { readonly subject: string; readonly reason: Reason }): Record<string, AttributePrimitive | readonly AttributePrimitive[]> => ({
        ...Record.fromEntries(
            Array.getSomes(
                Record.toEntries(Struct.omit(error.reason, ['_tag'])).map(([field, value]) => {
                    const entry = (attribute: AttributePrimitive | readonly AttributePrimitive[]) => [field, attribute] as const;
                    return isArray(value) ? Option.liftPredicate(Array.getSomes(value.map(toPrimitiveAttribute)), (items) => items.length === value.length).pipe(Option.map(entry)) : Option.map(toPrimitiveAttribute(value), entry);
                }),
            ),
        ),
        subject: error.subject,
        reason: error.reason._tag,
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReasonError };
