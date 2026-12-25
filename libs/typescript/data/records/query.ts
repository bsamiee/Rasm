import { Array, BigDecimal, Bytes, DateTime, Duration, Function, HashSet, Option, Order, Predicate, Rational, Record, Schema, SchemaAST, SemVer, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Stored<A> = undefined extends A ? Exclude<A, undefined> | null : A;

type Listed<A> = Exclude<A, readonly unknown[]> | Array.NonEmptyReadonlyArray<A>;

type Condition<Row> = {
    readonly [K in keyof Row & string]?: Listed<Stored<Row[K]>> | ({ readonly not?: Listed<Stored<Row[K]>> } & Partial<Record.ReadonlyRecord<keyof typeof bounds, Exclude<Row[K], null | undefined | readonly unknown[]>>>);
};

interface RecordQuery<Row> {
    readonly text?: string;
    readonly where?: Condition<Row> | Array.NonEmptyReadonlyArray<Condition<Row>>;
    readonly order?: readonly ((keyof Row & string) | { readonly descending: keyof Row & string })[];
    readonly limit?: number;
    readonly offset?: number;
}

const Named = Schema.Record(Schema.String, Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

const utf8 = new TextEncoder();

const between =
    <A>(is: Predicate.Refinement<unknown, A>, order: Order.Order<A>): Order.Order<unknown> =>
    (self, that) =>
        is(self) && is(that) ? order(self, that) : 0;

const byValue = Order.combineAll([
    between(Predicate.isString, (self, that) => (/[\u{E000}-\u{10FFFF}]/v.test(self) && /[\u{E000}-\u{10FFFF}]/v.test(that) ? Bytes.Order(utf8.encode(self), utf8.encode(that)) : Order.String(self, that))),
    between(Predicate.isNumber, Order.Number),
    between(Predicate.isBoolean, Order.Boolean),
    between(DateTime.isDateTime, DateTime.Order),
    between(Predicate.isDate, Order.Date),
    between(Predicate.isBigInt, Order.BigInt),
    between(BigDecimal.isBigDecimal, BigDecimal.Order),
    between(Duration.isDuration, Duration.Order),
    between(Rational.isRational, Rational.Order),
    between(SemVer.isSemVer, SemVer.Order),
    between(Predicate.isUint8Array, Bytes.Order),
    between(
        (value) => value instanceof URL,
        Order.mapInput(Order.String, ({ href }: URL) => href),
    ),
]);

const held = (value: unknown): Option.Option<unknown> => (Option.isOption(value) ? value : Option.fromNullishOr(value));

// --- [CONDITIONS]

const among = (values: unknown): Predicate.Predicate<Option.Option<unknown>> => {
    const wanted = HashSet.fromIterable(Array.ensure(values).map(held));
    return (value) => HashSet.has(wanted, value);
};

const bounded =
    (compare: (order: Order.Order<unknown>) => (that: unknown) => Predicate.Predicate<unknown>) =>
    (limit: unknown): Predicate.Predicate<Option.Option<unknown>> =>
        Option.exists(compare(byValue)(Option.getOrThrow(held(limit))));

const bounds = { gt: bounded(Order.isGreaterThan), gte: bounded(Order.isGreaterThanOrEqualTo), lt: bounded(Order.isLessThan), lte: bounded(Order.isLessThanOrEqualTo) };

const parts: Record.ReadonlyRecord<string, (operand: unknown) => Predicate.Predicate<Option.Option<unknown>>> = { ...bounds, among, not: Function.flow(among, Predicate.not) };

// --- [QUERY]

const exact = <const F extends Schema.Struct.Fields>(fields: F) => Named.check(Schema.isPropertyNames(Schema.Literals(Struct.keys(fields)))).pipe(Schema.decodeTo(Schema.Struct(fields)));

const RecordQuery = <const F extends Schema.Struct.Fields>({ fields }: { readonly fields: F }) => {
    const rules = Record.map(fields, (field: Schema.Constraint) => {
        const value = Schema.make<Schema.Top>((SchemaAST.isOptional(field.ast) ? Schema.NullOr(field) : field).ast);
        const single = value.check(Schema.makeFilter((candidate) => !Array.isArray(candidate), { expected: 'one value, or a list of values' }));
        const limit = single.check(Schema.makeFilter((candidate) => Option.isSome(held(candidate)), { expected: 'a value to compare with' }));
        const listed = Schema.Union([Schema.NonEmptyArray(value), single]);
        const compared = exact({ not: Schema.optionalKey(listed), ...Record.map(bounds, Function.constant(Schema.optionalKey(limit))) }).check(Schema.isMinProperties(1));
        return { rule: Schema.Union([listed, compared]), isListed: Schema.is(Schema.toType(listed)) };
    });
    const names = Schema.Literals(Struct.keys(fields));
    const condition = exact(Record.map(rules, ({ rule }) => Schema.optionalKey(rule)));
    const holds = (name: string, rule: unknown): Predicate.Predicate<Record.ReadonlyRecord<string, unknown>> => {
        const judge = Predicate.every(Record.collect(Predicate.isObject(rule) && rules[name]?.isListed(rule) === false ? rule : { among: rule }, (part, operand) => parts[part]?.(operand) ?? Function.constTrue));
        return (row) => judge(held(row[name]));
    };
    const query = exact({
        text: Schema.optionalKey(Schema.String),
        where: Schema.optionalKey(Schema.Union([condition, Schema.NonEmptyArray(condition)])),
        order: Schema.optionalKey(Schema.Array(Schema.Union([names, exact({ descending: names })]))),
        limit: Schema.optionalKey(Schema.Natural),
        offset: Schema.optionalKey(Schema.Natural),
    });
    const statics = {
        matches: (where: RecordQuery<Record.ReadonlyRecord<string, unknown>>['where'] = {}) => Predicate.some(Array.ensure<Record.ReadonlyRecord<string, unknown>>(where).map((conditions) => Predicate.every(Record.collect(conditions, holds)))),
        order: (terms: RecordQuery<Record.ReadonlyRecord<string, unknown>>['order'] = []) =>
            Order.combineAll(
                terms.map((term) => {
                    const { name, order } = Predicate.isString(term) ? { name: term, order: Order.flip(byValue) } : { name: term.descending, order: byValue };
                    return Order.mapInput(Order.flip(Option.makeOrder(order)), (row: Record.ReadonlyRecord<string, unknown>) => held(row[name]));
                }),
            ),
    };
    return Schema.make<
        Schema.Codec<RecordQuery<Schema.Struct.Type<F>>, RecordQuery<Schema.Struct.Encoded<F>>, Schema.Struct.DecodingServices<F>, Schema.Struct.EncodingServices<F>> & {
            readonly matches: (where: RecordQuery<Schema.Struct.Type<F>>['where']) => Predicate.Predicate<Schema.Struct.Type<F>>;
            readonly order: (order: RecordQuery<Schema.Struct.Type<F>>['order']) => Order.Order<Schema.Struct.Type<F>>;
        }
    >(query.ast, statics);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecordQuery };
