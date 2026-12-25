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

const orderWhere =
    <A>(is: Predicate.Refinement<unknown, A>, order: Order.Order<A>): Order.Order<unknown> =>
    (self, that) =>
        is(self) && is(that) ? order(self, that) : 0;

const byValue = Order.combineAll([
    orderWhere(Predicate.isString, (self, that) => (/[\u{E000}-\u{10FFFF}]/v.test(self) && /[\u{E000}-\u{10FFFF}]/v.test(that) ? Bytes.Order(utf8.encode(self), utf8.encode(that)) : Order.String(self, that))),
    orderWhere(Predicate.isNumber, Order.Number),
    orderWhere(Predicate.isBoolean, Order.Boolean),
    orderWhere(DateTime.isDateTime, DateTime.Order),
    orderWhere(Predicate.isDate, Order.Date),
    orderWhere(Predicate.isBigInt, Order.BigInt),
    orderWhere(BigDecimal.isBigDecimal, BigDecimal.Order),
    orderWhere(Duration.isDuration, Duration.Order),
    orderWhere(Rational.isRational, Rational.Order),
    orderWhere(SemVer.isSemVer, SemVer.Order),
    orderWhere(Predicate.isUint8Array, Bytes.Order),
    orderWhere(
        (value) => value instanceof URL,
        Order.mapInput(Order.String, ({ href }: URL) => href),
    ),
]);

const toOption = (value: unknown): Option.Option<unknown> => (Option.isOption(value) ? value : Option.fromNullishOr(value));

// --- [CONDITIONS]

const matchAny = (values: unknown): Predicate.Predicate<Option.Option<unknown>> => {
    const options = HashSet.fromIterable(Array.ensure(values).map(toOption));
    return (value) => HashSet.has(options, value);
};

const compareWith =
    (compare: (order: Order.Order<unknown>) => (that: unknown) => Predicate.Predicate<unknown>) =>
    (limit: unknown): Predicate.Predicate<Option.Option<unknown>> =>
        Option.exists(compare(byValue)(Option.getOrThrow(toOption(limit))));

const bounds = { gt: compareWith(Order.isGreaterThan), gte: compareWith(Order.isGreaterThanOrEqualTo), lt: compareWith(Order.isLessThan), lte: compareWith(Order.isLessThanOrEqualTo) };

const matchers: Record.ReadonlyRecord<string, (operand: unknown) => Predicate.Predicate<Option.Option<unknown>>> = { ...bounds, matchAny, not: Function.flow(matchAny, Predicate.not) };

// --- [QUERY]

const makeExactStruct = <const F extends Schema.Struct.Fields>(fields: F) => Named.check(Schema.isPropertyNames(Schema.Literals(Struct.keys(fields)))).pipe(Schema.decodeTo(Schema.Struct(fields)));

const RecordQuery = <const F extends Schema.Struct.Fields>({ fields }: { readonly fields: F }) => {
    const rules = Record.map(fields, (field: Schema.Constraint) => {
        const value = Schema.make<Schema.Top>((SchemaAST.isOptional(field.ast) ? Schema.NullOr(field) : field).ast);
        const single = value.check(Schema.makeFilter((candidate) => !Array.isArray(candidate), { expected: 'one value, or a list of values' }));
        const limit = single.check(Schema.makeFilter((candidate) => Option.isSome(toOption(candidate)), { expected: 'a value to compare with' }));
        const listed = Schema.Union([Schema.NonEmptyArray(value), single]);
        const compared = makeExactStruct({ not: Schema.optionalKey(listed), ...Record.map(bounds, Function.constant(Schema.optionalKey(limit))) }).check(Schema.isMinProperties(1));
        return { rule: Schema.Union([listed, compared]), isListed: Schema.is(Schema.toType(listed)) };
    });
    const names = Schema.Literals(Struct.keys(fields));
    const condition = makeExactStruct(Record.map(rules, ({ rule }) => Schema.optionalKey(rule)));
    const holds = (name: string, rule: unknown): Predicate.Predicate<Record.ReadonlyRecord<string, unknown>> => {
        const judge = Predicate.every(Record.collect(Predicate.isObject(rule) && rules[name]?.isListed(rule) === false ? rule : { matchAny: rule }, (part, operand) => matchers[part]?.(operand) ?? Function.constTrue));
        return (row) => judge(toOption(row[name]));
    };
    const query = makeExactStruct({
        text: Schema.optionalKey(Schema.String),
        where: Schema.optionalKey(Schema.Union([condition, Schema.NonEmptyArray(condition)])),
        order: Schema.optionalKey(Schema.Array(Schema.Union([names, makeExactStruct({ descending: names })]))),
        limit: Schema.optionalKey(Schema.Natural),
        offset: Schema.optionalKey(Schema.Natural),
    });
    const statics = {
        matches: (where: RecordQuery<Record.ReadonlyRecord<string, unknown>>['where'] = {}) => Predicate.some(Array.ensure<Record.ReadonlyRecord<string, unknown>>(where).map((conditions) => Predicate.every(Record.collect(conditions, holds)))),
        order: (terms: RecordQuery<Record.ReadonlyRecord<string, unknown>>['order'] = []) =>
            Order.combineAll(
                terms.map((term) => {
                    const { name, order } = Predicate.isString(term) ? { name: term, order: Order.flip(byValue) } : { name: term.descending, order: byValue };
                    return Order.mapInput(Order.flip(Option.makeOrder(order)), (row: Record.ReadonlyRecord<string, unknown>) => toOption(row[name]));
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
