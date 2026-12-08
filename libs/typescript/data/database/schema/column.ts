import { Array, Data, Filter, Function, Match, Option, Predicate, Record, Schema, SchemaAST, SchemaGetter, SchemaRepresentation, Struct, Tuple } from 'effect';
import { Statement } from 'effect/sql';
import type { ReconciliationError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type ColumnSchema = Schema.ConstraintCodec<unknown, string | number | Uint8Array | ArrayBuffer | readonly number[] | null>;
type Generated = Data.TaggedEnum<{
    Path: { readonly from: string; readonly path: Array.NonEmptyReadonlyArray<string>; readonly jsonPath: string };
    Where: { readonly where: readonly { readonly column: string; readonly negated: boolean; readonly values: Option.Option<Array.NonEmptyReadonlyArray<string | number>> }[] };
}>;
type Collection = Data.TaggedEnum<{
    Scalar: { readonly kind: keyof typeof kinds };
    Array: { readonly element: Collection };
    Map: { readonly value: Collection };
    Structs: { readonly members: Record.ReadonlyRecord<string, Collection> };
}>;
type Limit = number | bigint | Date;
type Range = Pick<SchemaRepresentation.FilterReviver<Partial<Record.ReadonlyRecord<'minimum' | 'maximum' | 'minCodePoints' | 'maxCodePoints' | 'minLength' | 'maxLength', Limit | undefined> & Record.ReadonlyRecord<'exclusiveMinimum' | 'exclusiveMaximum', Limit | true | undefined>>>, 'id' | 'payloadSchema'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const isAsciiText = Schema.is(Schema.String.check(Schema.isAscii()));
const asciiIds: ReadonlySet<string> = new Set(
    [
        SchemaRepresentation.isAsciiReviver,
        SchemaRepresentation.isUUIDReviver,
        SchemaRepresentation.isGUIDReviver,
        SchemaRepresentation.isULIDReviver,
        SchemaRepresentation.isBase64Reviver,
        SchemaRepresentation.isBase64UrlReviver,
        SchemaRepresentation.isStringFiniteReviver,
        SchemaRepresentation.isStringBigIntReviver,
    ].map(({ id }) => id),
);
const casing = { lower: SchemaRepresentation.isLowercasedReviver, upper: SchemaRepresentation.isUppercasedReviver };
const ranges = {
    number: [SchemaRepresentation.isGreaterThanReviver, SchemaRepresentation.isGreaterThanOrEqualToReviver, SchemaRepresentation.isLessThanReviver, SchemaRepresentation.isLessThanOrEqualToReviver, SchemaRepresentation.isBetweenReviver],
    bigint: [SchemaRepresentation.isGreaterThanBigIntReviver, SchemaRepresentation.isGreaterThanOrEqualToBigIntReviver, SchemaRepresentation.isLessThanBigIntReviver, SchemaRepresentation.isLessThanOrEqualToBigIntReviver, SchemaRepresentation.isBetweenBigIntReviver],
    date: [SchemaRepresentation.isGreaterThanDateReviver, SchemaRepresentation.isGreaterThanOrEqualToDateReviver, SchemaRepresentation.isLessThanDateReviver, SchemaRepresentation.isLessThanOrEqualToDateReviver, SchemaRepresentation.isBetweenDateReviver],
    codePoints: [SchemaRepresentation.isMinCodePointsReviver, SchemaRepresentation.isMaxCodePointsReviver, SchemaRepresentation.isBetweenCodePointsReviver],
    length: [SchemaRepresentation.isMinLengthReviver, SchemaRepresentation.isMaxLengthReviver, SchemaRepresentation.isBetweenLengthReviver],
} satisfies Record.ReadonlyRecord<string, readonly Range[]>;
const isLimit = Predicate.or(Predicate.isNumber, Predicate.or(Predicate.isBigInt, Predicate.isDate));

// --- [MODELS] --------------------------------------------------------------------------

class Column extends Data.Class<{
    readonly name: string;
    readonly schema: ColumnSchema;
    readonly kind: keyof typeof kinds;
    readonly collection: Option.Option<Collection>;
    readonly stringEncoded: boolean;
    readonly ascii: boolean;
    readonly refusals: readonly Parameters<typeof ReconciliationError.unsupported>[1][];
    readonly nullable: boolean;
    readonly literals: readonly (string | number)[];
    readonly bounds: readonly Data.TaggedEnum<{
        Compare: { readonly op: '>' | '>=' | '<' | '<='; readonly value: Limit; readonly subject: 'value' | 'codePoints' };
        MultipleOf: { readonly divisor: number };
        Cased: { readonly case: keyof typeof casing };
    }>[];
    readonly default: Option.Option<string | number>;
    readonly generated: Option.Option<Generated>;
    readonly renamedFrom: Option.Option<string>;
    readonly generation: number;
    readonly retype: boolean;
}> {
    // --- [CONSTRUCTORS]

    static readonly Generated = Data.taggedEnum<Generated>();
    static readonly Collection = Data.taggedEnum<Collection>();
    static readonly Bound = Data.taggedEnum<Column['bounds'][number]>();
    static readonly make = (
        name: string,
        schema: ColumnSchema,
        options: { readonly default?: Exclude<ColumnSchema['Encoded'], Uint8Array | ArrayBuffer | readonly number[]> | undefined; readonly generated?: Generated | undefined; readonly renamedFrom?: string | undefined; readonly generation?: number | undefined; readonly retype?: boolean | undefined } = {},
    ) => {
        const [nulls, values] = Array.partition(represent(schema.ast), Filter.tagged<SchemaRepresentation.Representation>()('Null'));
        const nullable = Array.isReadonlyArrayNonEmpty(nulls);
        const typed = represent(SchemaAST.toType(schema.ast));
        const decoded = single(typed).pipe(
            Option.filterMap(Filter.tagged<SchemaRepresentation.Representation>()('Declaration')),
            Option.filter(({ representation }) => nullable && representation?.id === SchemaRepresentation.OptionReviver.id),
            Option.flatMap(({ typeParameters }) => single(typeParameters)),
            Option.match({ onNone: () => typed.filter((node) => !(nullable && node._tag === 'Null')), onSome: flatten }),
        );
        const value = single(values);
        const decodedValue = single(decoded);
        const encodedChecks = Option.toArray(value).flatMap(checks);
        const decodedChecks = Option.toArray(decodedValue).flatMap(checks);
        const json = Option.exists(value, kinds.json);
        const strings = !json && Array.isReadonlyArrayNonEmpty(values) && values.every(kinds.text);
        const stringBigInts = strings && decoded.every(Predicate.isTagged('BigInt'));
        const stringEncoded = stringBigInts || (strings && decoded.every(kinds.real));
        const boolean = Array.isReadonlyArrayNonEmpty(decoded) && decoded.every(kinds.boolean);
        const groups = values.map(enumerated);
        const literals = Option.all(groups).pipe(
            Option.filter(() => !boolean),
            Option.map((members) => Array.dedupe(members.flat().filter(Predicate.or(Predicate.isString, Predicate.isNumber)))),
            Option.getOrElse(Array.empty),
        );
        const numbers = (stringEncoded ? decoded : values).filter(kinds.real);
        const numberChecks = stringEncoded ? decodedChecks : encodedChecks;
        const memberNumbers = Array.getSomes(groups).flat().filter(Predicate.isNumber);
        const numeric = Array.isReadonlyArrayNonEmpty(numbers) || (Array.isReadonlyArrayNonEmpty(literals) && literals.every(Predicate.isNumber));
        const textual = Option.exists(value, kinds.text);
        const primitives = new Set(values.flatMap(primitiveKinds));
        const conditions = {
            json,
            instant: textual && Option.exists(decodedValue, kinds.instant),
            decimal: textual && Option.exists(decodedValue, kinds.decimal),
            uuid: Option.exists(value, kinds.uuid),
            boolean,
            integer: stringBigInts || (numeric && numbers.every(kinds.integer) && memberNumbers.every(Number.isSafeInteger)),
            real: numeric,
            blob: values.some(kinds.blob) && primitives.size === 1,
        };
        const kind = Record.keys(conditions).find((candidate) => conditions[candidate]) ?? 'text';
        const ascii = Array.isReadonlyArrayNonEmpty(values) && values.every((node) => (kinds.text(node) && checks(node).some(({ id }) => asciiIds.has(id))) || Option.exists(enumerated(node), (members) => Array.isReadonlyArrayNonEmpty(members) && members.every(isAsciiText)));
        const defaultValue = Match.value(options.default).pipe(
            Match.when(Predicate.isString, Function.identity<string>),
            Match.when(Schema.is(Schema.Finite), (finite) => (finite === 0 ? 0 : finite)),
            Match.option,
        );
        const flags = {
            mixed: primitives.size > 1,
            unbounded: !numbers.every((node) => kinds.integer(node) || checks(node).some(({ id }) => id === SchemaRepresentation.isFiniteReviver.id)) || !memberNumbers.every(Number.isFinite),
            invalid: options.default !== undefined && !(options.default === null && nullable) && Option.isNone(defaultValue),
        };
        return new Column({
            name,
            schema,
            kind,
            collection: decodedValue.pipe(
                Option.filter(() => json),
                Option.flatMap(collection),
                Option.filter(Predicate.not(Column.Collection.$is('Scalar'))),
            ),
            stringEncoded,
            ascii,
            refusals: Record.keys(flags).filter((refusal) => flags[refusal]),
            nullable,
            literals,
            bounds: Array.dedupe([
                ...Match.value(kind).pipe(
                    Match.withReturnType<readonly Column['bounds'][number][]>(),
                    Match.when('integer', () => [
                        ...compare(numberChecks, ranges.number, 'value'),
                        ...compare(decodedChecks, ranges.bigint, 'value'),
                        ...payloads(numberChecks, SchemaRepresentation.isMultipleOfReviver)
                            .filter(({ divisor }) => Number.isSafeInteger(divisor) && divisor > 0)
                            .map(Column.Bound.MultipleOf),
                    ]),
                    Match.when('real', () => compare(numberChecks, ranges.number, 'value')),
                    Match.when('instant', () => compare(decodedChecks, ranges.date, 'value')),
                    Match.when('text', () => [...compare(encodedChecks, ranges.codePoints, 'codePoints'), ...compare(encodedChecks, ranges.length, 'codePoints').filter((bound) => ascii || (bound.op === '>=' && bound.value === 1))]),
                    Match.orElse(() => []),
                ),
                ...Record.keys(casing)
                    .filter((key) => encodedChecks.some(({ id }) => id === casing[key].id))
                    .map((key) => Column.Bound.Cased({ case: key })),
            ]),
            default: defaultValue,
            generated: Option.fromUndefinedOr(options.generated),
            renamedFrom: Option.fromUndefinedOr(options.renamedFrom),
            generation: options.generation ?? 0,
            retype: options.retype ?? false,
        });
    };

    // --- [SCHEMAS]

    static readonly Bytes = Schema.Union([Schema.Uint8Array, Schema.instanceOf(ArrayBuffer, { expected: ArrayBuffer.name }), Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 0xff })))]).pipe(
        Schema.decodeTo(Schema.Uint8Array, { decode: SchemaGetter.transform((bytes) => (Predicate.isUint8Array(bytes) ? bytes : new Uint8Array(bytes))), encode: SchemaGetter.passthroughSubtype() }),
    );
    static readonly Uuid = Schema.String.check(Schema.isUUID(7), Schema.isLowercased());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const flatten = (node: SchemaRepresentation.Representation): readonly SchemaRepresentation.Representation[] => (node._tag === 'Union' ? node.types.flatMap(flatten) : [node]);
const represent = (ast: SchemaAST.AST) => flatten(SchemaRepresentation.toRepresentation(ast, { referencePolicy: Function.constUndefined }).representation);
const single = <A>(nodes: readonly A[]) => Option.liftPredicate(nodes, Predicate.isTupleOf(1)).pipe(Option.map(Array.headNonEmpty));
const checks = (node: SchemaRepresentation.Representation | SchemaRepresentation.Check): readonly SchemaRepresentation.RepresentationAnnotation[] => ('checks' in node ? node.checks.flatMap((check: SchemaRepresentation.Check) => [...Array.fromNullishOr(check.representation), ...checks(check)]) : []);
const kinds = {
    json: (node) => node._tag === 'String' && node.content?.mediaType === 'application/json',
    instant: (node) => node._tag === 'Declaration' && [SchemaRepresentation.DateReviver, SchemaRepresentation.DateTimeUtcReviver].some(({ id }) => id === node.representation?.id),
    decimal: (node) => node._tag === 'Declaration' && node.representation?.id === SchemaRepresentation.BigDecimalReviver.id,
    uuid: (node) => node._tag === 'String' && checks(node).some(({ id }) => id === SchemaRepresentation.isUUIDReviver.id),
    boolean: Predicate.isTagged('Boolean'),
    integer: (node) => node._tag === 'BigInt' || (node._tag === 'Number' && checks(node).some(({ id }) => id === SchemaRepresentation.isIntReviver.id)),
    real: Predicate.isTagged('Number'),
    blob: (node) => node._tag === 'Declaration' && node.representation?.id === SchemaRepresentation.Uint8ArrayReviver.id,
    text: Predicate.isTagged('String'),
} satisfies Record.ReadonlyRecord<string, (node: SchemaRepresentation.Representation) => boolean>;
const enumerated = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.tag('Literal', ({ literal }) => [literal]),
    Match.tag('Enum', ({ enums }) => enums.map(Tuple.get(1))),
    Match.option,
);
const primitiveKinds = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<readonly (Statement.PrimitiveKind | SchemaRepresentation.Representation['_tag'])[]>(),
    Match.tag('String', 'TemplateLiteral', () => ['string']),
    Match.tag('Number', () => ['number']),
    Match.whenOr(kinds.blob, { _tag: 'Declaration', annotations: { expected: ArrayBuffer.name } }, { _tag: 'Arrays', elements: Array.isReadonlyArrayEmpty, rest: (rest: readonly SchemaRepresentation.Representation[]) => Option.exists(single(rest), kinds.integer) }, () => ['Uint8Array']),
    Match.orElse((node) => Option.match(enumerated(node), { onNone: () => [node._tag], onSome: Array.map(Statement.primitiveKind) })),
);
const payloads = <P>(annotations: readonly SchemaRepresentation.RepresentationAnnotation[], { id, payloadSchema }: Pick<SchemaRepresentation.FilterReviver<P>, 'id' | 'payloadSchema'>): readonly P[] =>
    annotations.filter((annotation) => annotation.id === id).flatMap(({ payload }) => Option.toArray(Schema.decodeOption(Schema.toCodecJson(payloadSchema))(payload)));
const compare = (annotations: readonly SchemaRepresentation.RepresentationAnnotation[], revivers: readonly Range[], subject: 'value' | 'codePoints') =>
    revivers
        .flatMap((reviver) => payloads(annotations, reviver))
        .flatMap(({ exclusiveMinimum, exclusiveMaximum, ...range }) => [
            ...Option.toArray(Array.findFirst([exclusiveMinimum, range.minimum, range.minCodePoints, range.minLength], isLimit)).map((limit) => Column.Bound.Compare({ op: exclusiveMinimum === undefined ? '>=' : '>', value: limit, subject })),
            ...Option.toArray(Array.findFirst([exclusiveMaximum, range.maximum, range.maxCodePoints, range.maxLength], isLimit)).map((limit) => Column.Bound.Compare({ op: exclusiveMaximum === undefined ? '<=' : '<', value: limit, subject })),
        ]);
const element = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<Option.Option<Collection>>(),
    Match.when({ _tag: 'Objects', indexSignatures: Array.isReadonlyArrayEmpty }, ({ propertySignatures }) =>
        Option.all(propertySignatures.map(({ isOptional, name, type }) => Option.all([Option.liftPredicate(name, Predicate.isString), collection(type)]).pipe(Option.filter(() => !isOptional)))).pipe(
            Option.filter((entries) => Array.isReadonlyArrayNonEmpty(entries)),
            Option.map((entries) => Column.Collection.Structs({ members: Record.fromEntries(entries) })),
        ),
    ),
    Match.orElse((item) => Option.map(collection(item), (inner) => Column.Collection.Array({ element: inner }))),
);
const collection = (node: SchemaRepresentation.Representation): Option.Option<Collection> =>
    Match.value(node).pipe(
        Match.tag('Arrays', ({ elements, rest }) =>
            single(rest).pipe(
                Option.filter(() => Array.isReadonlyArrayEmpty(elements)),
                Option.flatMap(element),
            ),
        ),
        Match.tag('Objects', ({ propertySignatures, indexSignatures }) =>
            single(indexSignatures).pipe(
                Option.filter(({ parameter }) => Array.isReadonlyArrayEmpty(propertySignatures) && parameter._tag === 'String'),
                Option.flatMap(({ type }) => collection(type)),
                Option.map((value) => Column.Collection.Map({ value })),
            ),
        ),
        Match.orElse((leaf) => Record.findFirst(Struct.omit(kinds, ['json', 'blob']), (matches) => matches(leaf)).pipe(Option.map(([kind]) => Column.Collection.Scalar({ kind })))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Column };
