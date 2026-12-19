import { ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Array, BigInt, ByteSize, Duration, type Effect, Formatter, Function, HashSet, Match, Metric, Number, Option, Predicate, Record, Result, Schema, SchemaAST, UndefinedOr } from 'effect';
import { MetricsError } from '#/errors';
import type { Boundaries } from '#/measurement/boundaries';
import { Unit } from '#/measurement/unit';

// --- [TYPES] ---------------------------------------------------------------------------

type InstrumentKind = 'counter' | 'upDownCounter' | 'gauge' | 'histogram';
type NumericInput<U extends Unit> = U extends typeof Unit.Time.Type ? number | Duration.Duration : U extends typeof Unit.Data.Type ? number | ByteSize.ByteSize : number;
type BigIntInput<U extends Unit> = U extends 'By' ? bigint | ByteSize.ByteSize : bigint;
type AttributeArgs<A> = {} extends A ? readonly [attributes?: A] : readonly [attributes: A];

interface Cap {
    readonly max: number;
    readonly overflow: string;
}

type EncodableField = Schema.Constraint & { readonly EncodingServices: never };
type EncodableSchema = Schema.Codec<unknown, unknown, unknown, never>;
type IsFiniteKey<K extends string> = K extends unknown ? ({} extends { readonly [P in K]: true } ? false : true) : never;
type BoundedScalar<A> = [Exclude<A, undefined>] extends [never] ? never : [Exclude<A, undefined>] extends [string | number | bigint | boolean] ? ([IsFiniteKey<`${Exclude<A, undefined> & (string | number | bigint)}`>] extends [true] ? A : never) : never;
type BoundedField<F extends Schema.Constraint> = F extends Schema.optionalKey<infer Inner> ? ([BoundedField<Inner>] extends [never] ? never : F) : F extends { readonly [capSymbol]: Cap } ? F : [BoundedScalar<F['Type']>] extends [never] ? never : F;
type BoundedFields<Fields extends Schema.Struct.Fields> = { readonly [K in keyof Fields]: BoundedField<Fields[K]> };
type BoundedSchema<S extends EncodableSchema> = S['EncodingServices'] extends never
    ? S extends { readonly to: Schema.Struct<infer Fields> }
        ? [Fields] extends [BoundedFields<Fields>]
            ? S
            : never
        : S extends Schema.Struct<infer Fields>
          ? [Fields] extends [BoundedFields<Fields>]
              ? S
              : never
          : never
    : never;

interface BaseOptions<U extends Unit, S extends EncodableSchema> {
    readonly name: string;
    readonly description?: string | undefined;
    readonly unit?: U | undefined;
    readonly attributes?: (S & BoundedSchema<S>) | undefined;
    readonly maxCardinality?: bigint | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const capSymbol: unique symbol = Symbol('@rasm/metrics/instrument/Capped');
const CAP_ANNOTATION = '~metrics/cap';
const NAME_PATTERN = /^[A-Za-z][\w\-.\/]{0,254}$/v;

// --- [MODELS] --------------------------------------------------------------------------

const EMPTY_SCHEMA = Schema.Struct({});

class Instrument<Kind extends InstrumentKind, Input, State, S extends EncodableSchema = typeof EMPTY_SCHEMA, A = S['Type']> {
    static readonly Name = Schema.String.check(Schema.isPattern(NAME_PATTERN, { expected: 'OpenTelemetry instrument name' })).pipe(Schema.brand('InstrumentName'));
    static readonly capSymbol: typeof capSymbol = capSymbol;
    static readonly capped = <Field extends Schema.Top & { readonly Type: string | number | boolean | bigint; readonly EncodingServices: never }>(
        schema: Field,
        options: { readonly max: number; readonly overflow?: string | undefined },
    ): Field['Rebuild'] & { readonly [capSymbol]: Cap } => {
        const cap: Cap = { max: options.max, overflow: options.overflow ?? ERROR_TYPE_VALUE_OTHER };
        return Object.assign(schema.pipe(Schema.annotateEncoded({ [CAP_ANNOTATION]: cap })), { [capSymbol]: cap });
    };
    static readonly cardinality = (schema: Schema.Top): Result.Result<bigint, MetricsError> => foldCardinality(SchemaAST.toEncoded(schema.ast))(HashSet.empty(), undefined);

    static counter<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: BaseOptions<U, Attrs> & { readonly bigint?: false | undefined }): Instrument<'counter', NumericInput<U>, Metric.CounterState<number>, Attrs>;
    static counter<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: BaseOptions<U, Attrs> & { readonly bigint: true }): Instrument<'counter', BigIntInput<U>, Metric.CounterState<bigint>, Attrs>;
    static counter<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(
        options: BaseOptions<U, Attrs> & { readonly bigint?: boolean | undefined },
    ): Instrument<'counter', NumericInput<U>, Metric.CounterState<number>, Attrs> | Instrument<'counter', BigIntInput<U>, Metric.CounterState<bigint>, Attrs> {
        return options.bigint === true
            ? Instrument.#create<'counter', BigIntInput<U>, Metric.CounterState<bigint>, Attrs>('counter', options, undefined, (name, unit) => Metric.counter(name, { description: options.description, attributes: { unit: Unit.symbol(unit) }, incremental: true, bigint: true }))
            : Instrument.#create<'counter', NumericInput<U>, Metric.CounterState<number>, Attrs>('counter', options, undefined, (name, unit) => adaptNumeric(Metric.counter(name, { description: options.description, attributes: { unit: Unit.symbol(unit) }, incremental: true }), unit));
    }

    static upDownCounter<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: BaseOptions<U, Attrs> & { readonly bigint?: false | undefined }): Instrument<'upDownCounter', NumericInput<U>, Metric.CounterState<number>, Attrs>;
    static upDownCounter<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: BaseOptions<U, Attrs> & { readonly bigint: true }): Instrument<'upDownCounter', BigIntInput<U>, Metric.CounterState<bigint>, Attrs>;
    static upDownCounter<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(
        options: BaseOptions<U, Attrs> & { readonly bigint?: boolean | undefined },
    ): Instrument<'upDownCounter', NumericInput<U>, Metric.CounterState<number>, Attrs> | Instrument<'upDownCounter', BigIntInput<U>, Metric.CounterState<bigint>, Attrs> {
        return options.bigint === true
            ? Instrument.#create<'upDownCounter', BigIntInput<U>, Metric.CounterState<bigint>, Attrs>('upDownCounter', options, undefined, (name, unit) => Metric.counter(name, { description: options.description, attributes: { unit: Unit.symbol(unit) }, incremental: false, bigint: true }))
            : Instrument.#create<'upDownCounter', NumericInput<U>, Metric.CounterState<number>, Attrs>('upDownCounter', options, undefined, (name, unit) => adaptNumeric(Metric.counter(name, { description: options.description, attributes: { unit: Unit.symbol(unit) }, incremental: false }), unit));
    }

    static gauge<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: BaseOptions<U, Attrs> & { readonly bigint?: false | undefined }): Instrument<'gauge', NumericInput<U>, Metric.GaugeState<number>, Attrs>;
    static gauge<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: BaseOptions<U, Attrs> & { readonly bigint: true }): Instrument<'gauge', BigIntInput<U>, Metric.GaugeState<bigint>, Attrs>;
    static gauge<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(
        options: BaseOptions<U, Attrs> & { readonly bigint?: boolean | undefined },
    ): Instrument<'gauge', NumericInput<U>, Metric.GaugeState<number>, Attrs> | Instrument<'gauge', BigIntInput<U>, Metric.GaugeState<bigint>, Attrs> {
        return options.bigint === true
            ? Instrument.#create<'gauge', BigIntInput<U>, Metric.GaugeState<bigint>, Attrs>('gauge', options, undefined, (name, unit) => Metric.gauge(name, { description: options.description, attributes: { unit: Unit.symbol(unit) }, bigint: true }))
            : Instrument.#create<'gauge', NumericInput<U>, Metric.GaugeState<number>, Attrs>('gauge', options, undefined, (name, unit) => adaptNumeric(Metric.gauge(name, { description: options.description, attributes: { unit: Unit.symbol(unit) } }), unit));
    }

    static histogram<U extends Unit = '1', Attrs extends EncodableSchema = typeof EMPTY_SCHEMA>(options: BaseOptions<U, Attrs> & { readonly boundaries: Boundaries }): Instrument<'histogram', NumericInput<U>, Metric.HistogramState, Attrs> {
        return Instrument.#create<'histogram', NumericInput<U>, Metric.HistogramState, Attrs>('histogram', options, options.boundaries, (name, unit) => adaptNumeric(Metric.histogram(name, { description: options.description, attributes: { unit: Unit.symbol(unit) }, boundaries: options.boundaries.values }), unit));
    }

    static #create<K extends InstrumentKind, V, St, Attrs extends EncodableSchema>(
        kind: K,
        options: BaseOptions<Unit, Attrs>,
        boundaries: K extends 'histogram' ? Boundaries : undefined,
        makeMetric: (name: typeof Instrument.Name.Type, unit: Unit) => Metric.Metric<V, St>,
    ): Instrument<K, V, St, Attrs> {
        const schema: EncodableSchema = options.attributes ?? EMPTY_SCHEMA;
        const unit = options.unit ?? '1';
        const { name, cardinality, encodedAst } = Result.getOrThrow(
            decodeName(options.name).pipe(
                Result.mapError((error) => MetricsError.of({ _tag: 'InvalidName' }, options.name, error)),
                Result.flatMap((validName) => {
                    const encoded = SchemaAST.toEncoded(schema.ast);
                    const decoded = SchemaAST.toType(schema.ast);
                    return SchemaAST.isObjects(encoded) && SchemaAST.isObjects(decoded) && encoded.indexSignatures.length === 0
                        ? Instrument.cardinality(schema).pipe(
                              Result.flatMap((count) =>
                                  options.maxCardinality !== undefined && (options.maxCardinality < 1n || count > options.maxCardinality)
                                      ? Result.fail(MetricsError.of({ _tag: 'CardinalityExceeded', cardinality: count, limit: options.maxCardinality }, validName))
                                      : Result.succeed({ name: validName, cardinality: count, encodedAst: encoded }),
                              ),
                          )
                        : Result.fail(MetricsError.of({ _tag: 'UnboundedAttributes' }, validName));
                }),
            ),
        );
        const capped: Record.ReadonlyRecord<string, Cap> = Record.fromEntries(
            Array.filterMap(encodedAst.propertySignatures, (property) => {
                const key = property.name;
                return Predicate.isString(key) ? Result.fromOption(readCap(property.type), Function.constVoid).pipe(Result.map((cap) => [key, cap] as const)) : Result.failVoid;
            }),
        );
        const inner = Predicate.hasProperty(schema, 'to') ? schema.to : schema;
        const fields = Schema.isSchema(inner) && Predicate.hasProperty(inner, 'fields') && isEncodedRecord(inner.fields) ? Record.filter(inner.fields, (field): field is EncodableField => Schema.isSchema(field)) : Record.empty<string, EncodableField>();
        const identityKeys = Record.fromEntries(Record.keys(fields).map((key) => [key, key] as const));
        const renamedKeys = Array.reduce(schema.ast.encoding ?? [], identityKeys, (current, link) =>
            link.transformation._tag === 'Transformation' && link.transformation.encode._tag === 'Transform'
                ? Result.getOrElse(
                      Result.try(() => decodeKeyMapRecord(link.transformation.encode.transform(current))),
                      Option.none,
                  ).pipe(Option.getOrElse(() => current))
                : current,
        );
        const keyMap = Record.fromEntries(Record.toEntries(renamedKeys).map(([encodedKey, decodedKey]) => [decodedKey, encodedKey] as const));
        return new Instrument<K, V, St, Attrs>({
            kind,
            name,
            description: options.description,
            unit,
            boundaries,
            cardinality,
            metric: makeMetric(name, unit),
            schema,
            capped,
            seen: Function.memoize((_registry: Metric.MetricRegistry) => Record.map(capped, () => new Set<string>())),
            fixedCapped: Record.empty(),
            fields,
            keyMap,
            hasEncodedKeys: Record.toEntries(keyMap).some(([decodedKey, encodedKey]) => decodedKey !== encodedKey),
            encodeRaw: makeRawEncoder(schema),
        });
    }

    readonly kind: Kind;
    readonly name: typeof Instrument.Name.Type;
    readonly description: string | undefined;
    readonly unit: Unit;
    readonly boundaries: Kind extends 'histogram' ? Boundaries : undefined;
    readonly cardinality: bigint;
    readonly metric: Metric.Metric<Input, State>;
    readonly schema: EncodableSchema & { readonly [capSymbol]?: BoundedSchema<S> };
    readonly #capped: Record.ReadonlyRecord<string, Cap>;
    readonly #seen: (registry: Metric.MetricRegistry) => Record.ReadonlyRecord<string, Set<string>>;
    readonly #fixedCapped: Record.ReadonlyRecord<string, string>;
    readonly #fields: Record.ReadonlyRecord<string, EncodableField>;
    readonly #keyMap: Record.ReadonlyRecord<string, string>;
    readonly #hasEncodedKeys: boolean;
    readonly #encodeRaw: (input: unknown) => Record.ReadonlyRecord<string, unknown>;

    private constructor(init: {
        readonly kind: Kind;
        readonly name: typeof Instrument.Name.Type;
        readonly description: string | undefined;
        readonly unit: Unit;
        readonly boundaries: Kind extends 'histogram' ? Boundaries : undefined;
        readonly cardinality: bigint;
        readonly metric: Metric.Metric<Input, State>;
        readonly schema: EncodableSchema;
        readonly capped: Record.ReadonlyRecord<string, Cap>;
        readonly seen: (registry: Metric.MetricRegistry) => Record.ReadonlyRecord<string, Set<string>>;
        readonly fixedCapped: Record.ReadonlyRecord<string, string>;
        readonly fields: Record.ReadonlyRecord<string, EncodableField>;
        readonly keyMap: Record.ReadonlyRecord<string, string>;
        readonly hasEncodedKeys: boolean;
        readonly encodeRaw: (input: unknown) => Record.ReadonlyRecord<string, unknown>;
    }) {
        this.kind = init.kind;
        this.name = init.name;
        this.description = init.description;
        this.unit = init.unit;
        this.boundaries = init.boundaries;
        this.cardinality = init.cardinality;
        this.metric = init.metric;
        this.schema = init.schema;
        this.#capped = init.capped;
        this.#seen = init.seen;
        this.#fixedCapped = init.fixedCapped;
        this.#fields = init.fields;
        this.#keyMap = init.keyMap;
        this.#hasEncodedKeys = init.hasEncodedKeys;
        this.#encodeRaw = init.encodeRaw;
    }

    encode(value: A, registry: Metric.MetricRegistry): Metric.Metric.AttributeSet {
        const seenByField = this.#seen(registry);
        return Record.filterMap(this.#encodeRaw(value), (fieldValue, key) =>
            UndefinedOr.match(fieldValue, {
                onUndefined: (): Result.Result<string, void> => Result.failVoid,
                onDefined: (defined): Result.Result<string, void> => {
                    const formatted = formatScalar(defined);
                    const cap = this.#capped[key];
                    const seenSet = seenByField[key];
                    return Result.succeed(cap !== undefined && seenSet !== undefined ? applyCap(seenSet, formatted, cap) : formatted);
                },
            }),
        );
    }

    add(this: Instrument<'counter' | 'upDownCounter', Input, State, S, A>, delta: Input, ...args: AttributeArgs<A>): Effect.Effect<void> {
        return this.#withTarget(args[0], (target) => Metric.update(target, delta));
    }

    set(this: Instrument<'gauge', Input, State, S, A>, value: Input, ...args: AttributeArgs<A>): Effect.Effect<void> {
        return this.#withTarget(args[0], (target) => Metric.update(target, value));
    }

    modify(this: Instrument<'gauge', Input, State, S, A>, delta: Input, ...args: AttributeArgs<A>): Effect.Effect<void> {
        return this.#withTarget(args[0], (target) => Metric.modify(target, delta));
    }

    record(this: Instrument<'histogram', Input, State, S, A>, value: Input, ...args: AttributeArgs<A>): Effect.Effect<void> {
        return this.#withTarget(args[0], (target) => Metric.update(target, value));
    }

    bind(attributes: A): Instrument<Kind, Input, State, typeof EMPTY_SCHEMA, Record.ReadonlyRecord<never, never>> {
        const { metric, fixedCapped } = this.#bindRaw(this.#encodeRaw(attributes));
        return new Instrument<Kind, Input, State, typeof EMPTY_SCHEMA, Record.ReadonlyRecord<never, never>>({
            kind: this.kind,
            name: this.name,
            description: this.description,
            unit: this.unit,
            boundaries: this.boundaries,
            cardinality: 1n,
            metric,
            schema: EMPTY_SCHEMA,
            capped: this.#capped,
            seen: this.#seen,
            fixedCapped,
            fields: Record.empty(),
            keyMap: Record.empty(),
            hasEncodedKeys: false,
            encodeRaw: Function.constant(Record.empty()),
        });
    }

    curry<const K extends keyof A & string>(fixed: Pick<A, K>): Instrument<Kind, Input, State, typeof EMPTY_SCHEMA, Omit<A, K>> {
        const fixedKeys: ReadonlySet<string> = new Set(Object.keys(fixed));
        const fixedFields = Record.filter(this.#fields, (_, key) => fixedKeys.has(key));
        const remainingFields = Record.filter(this.#fields, (_, key) => !fixedKeys.has(key));
        const fixedKeyMap = Record.filter(this.#keyMap, (_, key) => fixedKeys.has(key));
        const remainingKeyMap = Record.filter(this.#keyMap, (_, key) => !fixedKeys.has(key));
        const fixedSchema = makeStructSchema(fixedFields, fixedKeyMap, this.#hasEncodedKeys);
        const remainingSchema = makeStructSchema(remainingFields, remainingKeyMap, this.#hasEncodedKeys);
        const { metric, fixedCapped } = this.#bindRaw(makeRawEncoder(fixedSchema)(fixed));
        return new Instrument<Kind, Input, State, typeof EMPTY_SCHEMA, Omit<A, K>>({
            kind: this.kind,
            name: this.name,
            description: this.description,
            unit: this.unit,
            boundaries: this.boundaries,
            cardinality: Result.getOrElse(Instrument.cardinality(remainingSchema), () => 1n),
            metric,
            schema: EMPTY_SCHEMA,
            capped: this.#capped,
            seen: this.#seen,
            fixedCapped,
            fields: remainingFields,
            keyMap: remainingKeyMap,
            hasEncodedKeys: Record.toEntries(remainingKeyMap).some(([decodedKey, encodedKey]) => decodedKey !== encodedKey),
            encodeRaw: makeRawEncoder(remainingSchema),
        });
    }

    remove(...args: readonly [attributes?: A]): Effect.Effect<void> {
        return this.#withTarget(args[0], Metric.remove);
    }

    value(...args: readonly [attributes?: A]): Effect.Effect<State> {
        return this.#withTarget(args[0], Metric.value);
    }

    #applyFixedCapped(registry: Metric.MetricRegistry): Metric.Metric.AttributeSet {
        const seenByField = this.#seen(registry);
        return Record.map(this.#fixedCapped, (rawValue, key) => {
            const cap = this.#capped[key];
            const seenSet = seenByField[key];
            return cap !== undefined && seenSet !== undefined ? applyCap(seenSet, rawValue, cap) : rawValue;
        });
    }

    #bindRaw(raw: Record.ReadonlyRecord<string, unknown>): { readonly metric: Metric.Metric<Input, State>; readonly fixedCapped: Record.ReadonlyRecord<string, string> } {
        const [fixedCappedAdded, fixedStatic] = Record.partition(
            Record.filterMap(raw, (value) => (value === undefined ? Result.failVoid : Result.succeed(formatScalar(value)))),
            (formatted, key) => (this.#capped[key] !== undefined ? Result.succeed(formatted) : Result.fail(formatted)),
        );
        return {
            metric: Record.isEmptyReadonlyRecord(fixedStatic) ? this.metric : Metric.withAttributes(this.metric, fixedStatic),
            fixedCapped: (Record.isEmptyReadonlyRecord(fixedCappedAdded) ? this.#fixedCapped : undefined) ?? (Record.isEmptyReadonlyRecord(this.#fixedCapped) ? fixedCappedAdded : { ...this.#fixedCapped, ...fixedCappedAdded }),
        };
    }

    #withTarget<Out>(attributes: A | undefined, run: (metric: Metric.Metric<Input, State>) => Effect.Effect<Out>): Effect.Effect<Out> {
        return attributes === undefined && Record.isEmptyReadonlyRecord(this.#fixedCapped)
            ? run(this.metric)
            : Metric.MetricRegistry.use((registry) => {
                  const fixedCapped = Record.isEmptyReadonlyRecord(this.#fixedCapped) ? undefined : this.#applyFixedCapped(registry);
                  const callEncoded = UndefinedOr.map(attributes, (value) => this.encode(value, registry));
                  const merged = fixedCapped !== undefined && callEncoded !== undefined ? { ...fixedCapped, ...callEncoded } : (callEncoded ?? fixedCapped);
                  return run(merged === undefined || Record.isEmptyReadonlyRecord(merged) ? this.metric : Metric.withAttributes(this.metric, merged));
              });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeName = Schema.decodeResult(Instrument.Name);
const decodeCap = Schema.decodeUnknownOption(Schema.Struct({ max: Schema.Int.check(Schema.isGreaterThan(0)), overflow: Schema.NonEmptyString }));
const isEncodedRecord = Schema.is(Schema.Record(Schema.String, Schema.Unknown));
const decodeKeyMapRecord = Schema.decodeUnknownOption(Schema.Record(Schema.String, Schema.String));
const isTimeUnit = Schema.is(Unit.Time);
const isDataUnit = Schema.is(Unit.Data);

const unbounded = (field: string | undefined, detail: string): MetricsError =>
    MetricsError.of(field === undefined ? { _tag: 'UnboundedAttributes' } : { _tag: 'UnboundedAttributes', field }, field === undefined ? detail : `${field}: ${detail}`);

const readCap = (ast: SchemaAST.AST): Option.Option<Cap> => Array.findFirst([...(ast.checks ?? []).toReversed().map((check) => check.annotations), ast.annotations], (annotations) => decodeCap(annotations?.[CAP_ANNOTATION]));

const containsUndefined = (ast: SchemaAST.AST): boolean => SchemaAST.isUndefined(ast) || (SchemaAST.isUnion(ast) && ast.types.some(containsUndefined));

const unitCardinality = Function.constant(Function.constant(Result.succeed(1n)));
const failUnbounded = (ast: SchemaAST.AST) => (_: HashSet.HashSet<SchemaAST.AST>, field: string | undefined): Result.Result<bigint, MetricsError> => Result.fail(unbounded(field, ast._tag));
const cappedScalar = (ast: SchemaAST.AST) => (_: HashSet.HashSet<SchemaAST.AST>, field: string | undefined): Result.Result<bigint, MetricsError> =>
    Option.match(readCap(ast), { onSome: ({ max }) => Result.succeed(BigInt.BigInt(max) + 1n), onNone: () => Result.fail(unbounded(field, ast._tag)) });

const foldCardinality: (ast: SchemaAST.AST) => (visited: HashSet.HashSet<SchemaAST.AST>, field: string | undefined) => Result.Result<bigint, MetricsError> = Match.typeTags<
    SchemaAST.AST,
    (visited: HashSet.HashSet<SchemaAST.AST>, field: string | undefined) => Result.Result<bigint, MetricsError>
>()({
    Never: () => () => Result.succeed(0n),
    Null: unitCardinality,
    Undefined: unitCardinality,
    Void: unitCardinality,
    UniqueSymbol: unitCardinality,
    Literal: unitCardinality,
    Boolean: () => () => Result.succeed(2n),
    Enum: (ast) => () => Result.succeed(BigInt.BigInt(new Set(ast.enums.map(([, enumValue]) => enumValue)).size)),
    String: cappedScalar,
    Number: cappedScalar,
    BigInt: cappedScalar,
    Union: (ast) => (visited, field) =>
        Option.match(readCap(ast), {
            onSome: ({ max }) => Result.succeed(BigInt.BigInt(max) + 1n),
            onNone: () =>
                ast.types.every(SchemaAST.isLiteral)
                    ? Result.succeed(BigInt.BigInt(new Set(ast.types.map((member) => member.literal)).size))
                    : Result.all(ast.types.map((member) => foldCardinality(member)(visited, field))).pipe(Result.map(BigInt.sumAll)),
        }),
    TemplateLiteral: (ast) => (visited, field) =>
        Option.match(readCap(ast), {
            onSome: ({ max }) => Result.succeed(BigInt.BigInt(max) + 1n),
            onNone: () => Result.all(ast.parts.map((part) => foldCardinality(part)(visited, field))).pipe(Result.map(BigInt.multiplyAll)),
        }),
    Objects: (ast) => (visited, field) =>
        (field !== undefined ? Result.fail(unbounded(field, 'nested object')) : undefined) ??
        (ast.indexSignatures.length > 0 ? Result.fail(unbounded(field, 'index signature')) : undefined) ??
        Result.all(
            ast.propertySignatures.map((property) =>
                Predicate.isString(property.name)
                    ? foldCardinality(property.type)(visited, property.name).pipe(Result.map((count) => (property.type.context?.isOptional === true && !containsUndefined(property.type) ? count + 1n : count)))
                    : Result.fail(unbounded(String(property.name), 'symbol key')),
            ),
        ).pipe(Result.map(BigInt.multiplyAll)),
    Suspend: (ast) => (visited, field) => (HashSet.has(visited, ast) ? Result.fail(unbounded(field, 'cyclic schema')) : foldCardinality(ast.thunk())(HashSet.add(visited, ast), field)),
    Any: failUnbounded,
    Unknown: failUnbounded,
    Symbol: failUnbounded,
    ObjectKeyword: failUnbounded,
    Arrays: failUnbounded,
    Declaration: failUnbounded,
});

const applyCap = (seen: Set<string>, value: string, cap: Cap): string => (value === cap.overflow || seen.has(value) ? value : undefined) ?? (seen.size < cap.max ? Function.SK(seen.add(value), value) : cap.overflow);

const formatScalar = (value: unknown): string => (Predicate.isString(value) ? value : undefined) ?? (Predicate.isBoolean(value) || Predicate.isNumber(value) || Predicate.isBigInt(value) ? String(value) : undefined) ?? Formatter.format(value);

const adaptNumeric = <St>(metric: Metric.Metric<number, St>, unit: Unit): Metric.Metric<number | Duration.Duration | ByteSize.ByteSize, St> =>
    Metric.mapInput(
        metric,
        (isTimeUnit(unit) ? (input: number | Duration.Duration | ByteSize.ByteSize): number => (Duration.isDuration(input) ? Unit.fromDuration(input, unit) : undefined) ?? (Predicate.isNumber(input) ? input : Number.Number.NaN) : undefined) ??
            (isDataUnit(unit) ? (input: number | Duration.Duration | ByteSize.ByteSize): number => (ByteSize.isByteSize(input) ? Unit.fromByteSize(input, unit) : undefined) ?? (Predicate.isNumber(input) ? input : Number.Number.NaN) : undefined) ??
            ((input: number | Duration.Duration | ByteSize.ByteSize): number => (Predicate.isNumber(input) ? input : Number.Number.NaN)),
    );

const makeRawEncoder = (schema: EncodableSchema): ((input: unknown) => Record.ReadonlyRecord<string, unknown>) => {
    const encodeUnknown = Schema.encodeUnknownSync(schema);
    return (input) => {
        const encoded = encodeUnknown(input);
        return isEncodedRecord(encoded) ? encoded : Record.empty();
    };
};

const makeStructSchema = (fields: Record.ReadonlyRecord<string, EncodableField>, keyMap: Record.ReadonlyRecord<string, string>, hasEncodedKeys: boolean): EncodableSchema =>
    hasEncodedKeys ? Schema.Struct(fields).pipe(Schema.encodeKeys(keyMap)) : Schema.Struct(fields);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Instrument };
