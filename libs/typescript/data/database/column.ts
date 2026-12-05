import { Array, Data, Filter, Function, Match, Option, Predicate, pipe, Record, Schema, SchemaAST, SchemaGetter, SchemaRepresentation, Struct, Tuple } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ColumnSchema = Schema.ConstraintCodec<unknown, string | number | Uint8Array | ArrayBuffer | readonly number[] | null>;
type Kind = 'text' | 'uuid' | 'json' | 'instant' | 'integer' | 'decimal' | 'real' | 'boolean' | 'blob';
type Generated = Data.TaggedEnum<{
    Path: { readonly from: string; readonly path: Array.NonEmptyReadonlyArray<string>; readonly jsonPath: string };
    Where: { readonly where: readonly { readonly column: string; readonly negated: boolean; readonly values: Option.Option<Array.NonEmptyReadonlyArray<string | number>> }[] };
}>;
type Collection = Data.TaggedEnum<{
    Scalar: { readonly kind: Kind };
    Array: { readonly element: Collection };
    Map: { readonly value: Collection };
    Structs: { readonly members: Readonly<Record<string, Collection>> };
}>;
type Limit = number | bigint | Date;
type RangePayload = Readonly<Partial<Record<'minimum' | 'maximum' | 'minCodePoints' | 'maxCodePoints' | 'minLength' | 'maxLength', Limit | undefined>>> & Readonly<Partial<Record<'exclusiveMinimum' | 'exclusiveMaximum', Limit | true | undefined>>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const emptyChecks: ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]> = new Map();
const instant = { _tag: 'Declaration', representation: { id: Match.is(SchemaRepresentation.DateReviver.id, SchemaRepresentation.DateTimeUtcReviver.id) } } as const;
const decimal = { _tag: 'Declaration', representation: { id: SchemaRepresentation.BigDecimalReviver.id } } as const;
const isAsciiText = Schema.is(Schema.String.check(Schema.isAscii()));
const isFiniteNumber = Schema.is(Schema.Finite);
const asciiIds: ReadonlySet<string> = new Set([
    SchemaRepresentation.isAsciiReviver.id,
    SchemaRepresentation.isUUIDReviver.id,
    SchemaRepresentation.isGUIDReviver.id,
    SchemaRepresentation.isULIDReviver.id,
    SchemaRepresentation.isBase64Reviver.id,
    SchemaRepresentation.isBase64UrlReviver.id,
    SchemaRepresentation.isStringFiniteReviver.id,
    SchemaRepresentation.isStringBigIntReviver.id,
]);

// --- [MODELS] --------------------------------------------------------------------------

const RawBuffer = Schema.declare((value): value is ArrayBuffer => value instanceof ArrayBuffer, { identifier: 'ArrayBuffer', expected: 'ArrayBuffer' });

class Column extends Data.Class<{
    readonly name: string;
    readonly schema: ColumnSchema;
    readonly kind: Kind;
    readonly collection: Option.Option<Collection>;
    readonly stringEncoded: boolean;
    readonly ascii: boolean;
    readonly refusals: readonly ('unbounded' | 'mixed' | 'invalid')[];
    readonly nullable: boolean;
    readonly literals: readonly (string | number)[];
    readonly bounds: readonly Data.TaggedEnum<{
        Compare: { readonly op: '>' | '>=' | '<' | '<='; readonly value: Limit; readonly subject: 'value' | 'codePoints' };
        MultipleOf: { readonly divisor: number };
        Cased: { readonly case: 'lower' | 'upper' };
    }>[];
    readonly default: Option.Option<string | number>;
    readonly generated: Option.Option<Generated>;
    readonly renamedFrom: Option.Option<string>;
    readonly generation: number;
    readonly retype: boolean;
}> {
    static readonly Generated = Data.taggedEnum<Generated>();
    static readonly Collection = Data.taggedEnum<Collection>();
    static readonly Bound = Data.taggedEnum<Column['bounds'][number]>();
    static readonly Bytes = Schema.Union([Schema.Uint8Array, RawBuffer, Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 0xff })))]).pipe(
        Schema.decodeTo(Schema.Uint8Array, { decode: SchemaGetter.transform((bytes) => (Predicate.isUint8Array(bytes) ? bytes : new Uint8Array(bytes))), encode: SchemaGetter.passthroughSubtype() }),
    );
    static readonly Uuid = Schema.String.check(Schema.isUUID(7), Schema.isLowercased());
    static readonly make = (
        name: string,
        schema: ColumnSchema,
        options: {
            readonly default?: Exclude<ColumnSchema['Encoded'], Uint8Array | ArrayBuffer | readonly number[]> | undefined;
            readonly generated?: Generated | undefined;
            readonly renamedFrom?: string | undefined;
            readonly generation?: number | undefined;
            readonly retype?: boolean | undefined;
        } = {},
    ) => {
        const inspected = inspectSchema(schema.ast);
        const defaultValue = Match.value(options.default).pipe(
            Match.when(Predicate.isString, Function.identity<string>),
            Match.when(isFiniteNumber, (value) => (value === 0 ? 0 : value)),
            Match.option,
        );
        const invalidDefault = options.default !== undefined && !(options.default === null && inspected.nullable) && Option.isNone(defaultValue);
        return new Column({
            name,
            schema,
            ...inspected,
            refusals: invalidDefault ? [...inspected.refusals, 'invalid'] : inspected.refusals,
            default: defaultValue,
            generated: Option.fromUndefinedOr(options.generated),
            renamedFrom: Option.fromUndefinedOr(options.renamedFrom),
            generation: options.generation ?? 0,
            retype: options.retype ?? false,
        });
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const flattenUnion = (node: SchemaRepresentation.Representation): readonly SchemaRepresentation.Representation[] => (node._tag === 'Union' ? node.types.flatMap(flattenUnion) : [node]);
const represent = (ast: SchemaAST.AST): readonly SchemaRepresentation.Representation[] => flattenUnion(SchemaRepresentation.toRepresentation(ast, { referencePolicy: Function.constUndefined }).representation);
const expandCheck = (check: SchemaRepresentation.Check): readonly SchemaRepresentation.Check[] => (check._tag === 'FilterGroup' ? [check, ...check.checks.flatMap(expandCheck)] : [check]);
const nodeChecks = (node: SchemaRepresentation.Representation | undefined): ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]> =>
    node === undefined || node._tag === 'Reference' || Array.isReadonlyArrayEmpty(node.checks) ? emptyChecks : Map.groupBy(Array.flatMapNullishOr(node.checks.flatMap(expandCheck), Struct.get('representation')), Struct.get('id'));
const isUint8Array = (node: SchemaRepresentation.Representation): boolean => node._tag === 'Declaration' && node.representation?.id === SchemaRepresentation.Uint8ArrayReviver.id;
const isArrayBuffer = (node: SchemaRepresentation.Representation): boolean => node._tag === 'Declaration' && node.annotations?.['identifier'] === 'ArrayBuffer';
const isByteArray = (node: SchemaRepresentation.Representation): boolean =>
    node._tag === 'Arrays' && Array.isReadonlyArrayEmpty(node.elements) && Predicate.isTupleOf(node.rest, 1) && node.rest[0]._tag === 'Number' && nodeChecks(node.rest[0]).has(SchemaRepresentation.isIntReviver.id);
const isBlobNode = (node: SchemaRepresentation.Representation): boolean => isUint8Array(node) || isArrayBuffer(node) || isByteArray(node);
const isAsciiMember = ([, member]: readonly [string, string | number]) => Predicate.isString(member) && isAsciiText(member);
const isAsciiNode = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.tag('String', (node) => !asciiIds.isDisjointFrom(nodeChecks(node))),
    Match.tag('Literal', ({ literal }) => Predicate.isString(literal) && isAsciiText(literal)),
    Match.tag('Enum', ({ enums }) => Array.isReadonlyArrayNonEmpty(enums) && enums.every(isAsciiMember)),
    Match.orElse(Function.constFalse),
);
const stringKind = (node: SchemaRepresentation.Representation | undefined, decoded: SchemaRepresentation.Representation | undefined, checks: ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]>): Option.Option<Kind> => {
    if (node?._tag !== 'String') {
        return Option.none();
    }
    if (node.content?.mediaType === 'application/json') {
        return Option.some('json');
    }
    return Match.value(decoded).pipe(
        Match.withReturnType<Kind>(),
        Match.when(instant, Function.constant('instant')),
        Match.when(decimal, Function.constant('decimal')),
        Match.option,
        Option.orElse(() => (checks.has(SchemaRepresentation.isUUIDReviver.id) ? Option.some<Kind>('uuid') : Option.none())),
    );
};
const classifyKind = (stringDerived: Option.Option<Kind>, flags: { readonly boolean: boolean; readonly integer: boolean; readonly numeric: boolean; readonly blob: boolean }): Kind =>
    Option.getOrElse(stringDerived, () =>
        Match.value(flags).pipe(
            Match.withReturnType<Kind>(),
            Match.when({ boolean: true }, Function.constant('boolean')),
            Match.when({ integer: true }, Function.constant('integer')),
            Match.when({ numeric: true }, Function.constant('real')),
            Match.when({ blob: true }, Function.constant('blob')),
            Match.orElse(Function.constant('text')),
        ),
    );
const allTagged = <T extends SchemaRepresentation.Representation['_tag']>(nodes: readonly SchemaRepresentation.Representation[], tag: T) => Array.isReadonlyArrayNonEmpty(nodes) && nodes.every(Predicate.isTagged(tag));
const singleNode = (nodes: readonly SchemaRepresentation.Representation[]) => (Predicate.isTupleOf(nodes, 1) ? Array.headNonEmpty(nodes) : undefined);
const isBoundedCheck = (checks: ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]>) => checks.has(SchemaRepresentation.isFiniteReviver.id) || checks.has(SchemaRepresentation.isIntReviver.id);
const inspectSchema = (ast: SchemaAST.AST) => {
    const [nulls, values] = Array.partition(represent(ast), Filter.tagged<SchemaRepresentation.Representation>()('Null'));
    const nullable = Array.isReadonlyArrayNonEmpty(nulls);
    const decoded = represent(SchemaAST.toType(ast)).filter((node) => !(nullable && node._tag === 'Null'));
    const singleValue = singleNode(values);
    const singleDecoded = singleNode(decoded);
    const encodedChecks = nodeChecks(singleValue);
    const decodedChecks = nodeChecks(singleDecoded);
    const allStrings = allTagged(values, 'String');
    const stringBigInts = allStrings && allTagged(decoded, 'BigInt');
    const stringEncoded = stringBigInts || (allStrings && allTagged(decoded, 'Number'));
    const boolean = allTagged(decoded, 'Boolean');
    const literalGroups = values.map(readLiteralMembers);
    const literals = boolean ? [] : Option.getOrElse(Option.map(Option.all(literalGroups), extractLiterals), Array.empty);
    const numberChecks = (stringEncoded ? decoded : values).filter(Predicate.isTagged('Number')).map(nodeChecks);
    const memberNumbers = Array.getSomes(literalGroups).flat().filter(Predicate.isNumber);
    const numeric = Array.isReadonlyArrayNonEmpty(numberChecks) || (Array.isReadonlyArrayNonEmpty(literals) && literals.every(Predicate.isNumber));
    const integer = stringBigInts || (numeric && numberChecks.every((checks) => checks.has(SchemaRepresentation.isIntReviver.id)) && memberNumbers.every(Number.isSafeInteger));
    const kind = classifyKind(stringKind(singleValue, singleDecoded, encodedChecks), { boolean, integer, numeric, blob: values.some(isUint8Array) && values.every(isBlobNode) });
    const ascii = Array.isReadonlyArrayNonEmpty(values) && values.every(isAsciiNode);
    const unbounded = (Array.isReadonlyArrayNonEmpty(numberChecks) && !numberChecks.every(isBoundedCheck)) || !memberNumbers.every(Number.isFinite);
    const mixed = new Set(values.flatMap(classifyEncoding)).size > 1;
    return {
        kind,
        collection: kind === 'json' && singleDecoded !== undefined ? Option.filter(inspectCollection(singleDecoded), Predicate.not(Column.Collection.$is('Scalar'))) : Option.none(),
        stringEncoded,
        ascii,
        refusals: [...(mixed ? (['mixed'] as const) : []), ...(unbounded ? (['unbounded'] as const) : [])],
        nullable,
        literals,
        bounds: extractBounds(encodedChecks, decodedChecks, stringEncoded, ascii, kind),
    };
};
const extractLiterals = (groups: readonly (readonly (string | number | boolean | bigint)[])[]) => Array.dedupe(Array.flatten(groups).filter(Predicate.or(Predicate.isString, Predicate.isNumber)));
const compileReviver = <P>({ id, payloadSchema }: Pick<SchemaRepresentation.FilterReviver<P>, 'id' | 'payloadSchema'>) => {
    const decode = Schema.decodeOption(Schema.toCodecJson(payloadSchema));
    return { id, filter: Filter.fromPredicateOption(({ payload }: SchemaRepresentation.RepresentationAnnotation) => decode(payload)) };
};
const revivers = {
    number: [SchemaRepresentation.isGreaterThanReviver, SchemaRepresentation.isGreaterThanOrEqualToReviver, SchemaRepresentation.isLessThanReviver, SchemaRepresentation.isLessThanOrEqualToReviver, SchemaRepresentation.isBetweenReviver].map(compileReviver<RangePayload>),
    codePoints: [SchemaRepresentation.isMinCodePointsReviver, SchemaRepresentation.isMaxCodePointsReviver, SchemaRepresentation.isBetweenCodePointsReviver].map(compileReviver<RangePayload>),
    length: [SchemaRepresentation.isMinLengthReviver, SchemaRepresentation.isMaxLengthReviver, SchemaRepresentation.isBetweenLengthReviver].map(compileReviver<RangePayload>),
    typed: [
        SchemaRepresentation.isGreaterThanBigIntReviver,
        SchemaRepresentation.isGreaterThanOrEqualToBigIntReviver,
        SchemaRepresentation.isLessThanBigIntReviver,
        SchemaRepresentation.isLessThanOrEqualToBigIntReviver,
        SchemaRepresentation.isBetweenBigIntReviver,
        SchemaRepresentation.isGreaterThanDateReviver,
        SchemaRepresentation.isGreaterThanOrEqualToDateReviver,
        SchemaRepresentation.isLessThanDateReviver,
        SchemaRepresentation.isLessThanOrEqualToDateReviver,
        SchemaRepresentation.isBetweenDateReviver,
    ].map(compileReviver<RangePayload>),
    multipleOf: [compileReviver(SchemaRepresentation.isMultipleOfReviver)],
} as const;
const runRevivers = <P>(compiled: readonly ReturnType<typeof compileReviver<P>>[], checks: ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]>) =>
    checks.size === 0 ? [] : compiled.flatMap(({ id, filter }) => Array.filterMap(checks.get(id) ?? [], filter));
const boundsFromRanges = (subject: 'value' | 'codePoints', ranges: readonly RangePayload[]) =>
    ranges.flatMap(({ minimum, maximum, minCodePoints, maxCodePoints, minLength, maxLength, exclusiveMinimum, exclusiveMaximum }) => {
        const lower = exclusiveMinimum === undefined || exclusiveMinimum === true ? (minimum ?? minCodePoints ?? minLength) : exclusiveMinimum;
        const upper = exclusiveMaximum === undefined || exclusiveMaximum === true ? (maximum ?? maxCodePoints ?? maxLength) : exclusiveMaximum;
        return [...(lower === undefined ? [] : [Column.Bound.Compare({ op: exclusiveMinimum === undefined ? '>=' : '>', value: lower, subject })]), ...(upper === undefined ? [] : [Column.Bound.Compare({ op: exclusiveMaximum === undefined ? '<=' : '<', value: upper, subject })])];
    });
const isPositiveSafeDivisor = ({ divisor }: { readonly divisor: number }) => Number.isSafeInteger(divisor) && divisor > 0;
const extractBounds = (
    encodedChecks: ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]>,
    decodedChecks: ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]>,
    stringEncoded: boolean,
    ascii: boolean,
    kind: Kind,
) => {
    const numberChecks = stringEncoded ? decodedChecks : encodedChecks;
    const lengths = kind === 'text' ? runRevivers(revivers.length, encodedChecks) : [];
    const lengthRanges: readonly RangePayload[] = ascii ? lengths : lengths.filter(({ minLength, minimum }) => (minLength ?? minimum) === 1).map(Function.constant({ minLength: 1 }));
    const multiples = kind === 'integer' ? runRevivers(revivers.multipleOf, numberChecks).filter(isPositiveSafeDivisor).map(Column.Bound.MultipleOf) : [];
    const textBounds = kind === 'text' ? boundsFromRanges('codePoints', [...runRevivers(revivers.codePoints, encodedChecks), ...lengthRanges]) : [];
    return Array.dedupe([
        ...boundsFromRanges('value', runRevivers(revivers.number, numberChecks)),
        ...multiples,
        ...textBounds,
        ...boundsFromRanges('value', runRevivers(revivers.typed, decodedChecks)),
        ...(encodedChecks.has(SchemaRepresentation.isLowercasedReviver.id) ? [Column.Bound.Cased({ case: 'lower' })] : []),
        ...(encodedChecks.has(SchemaRepresentation.isUppercasedReviver.id) ? [Column.Bound.Cased({ case: 'upper' })] : []),
    ]);
};
const classifyEncoding = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<readonly string[]>(),
    Match.tag('Literal', ({ literal }) => [typeof literal]),
    Match.tag('Enum', ({ enums }) => enums.map(([, member]) => typeof member)),
    Match.tag('String', 'TemplateLiteral', () => ['string']),
    Match.tag('Number', () => ['number']),
    Match.when(isBlobNode, () => ['blob']),
    Match.orElse(({ _tag }) => [_tag]),
);
const readLiteralMembers = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.tag('Literal', ({ literal }) => [literal]),
    Match.tag('Enum', ({ enums }) => enums.map(Tuple.get(1))),
    Match.option,
);
const inspectStructField = ({ isOptional, name, type }: SchemaRepresentation.PropertySignature): Option.Option<readonly [string, Collection]> =>
    !isOptional && Predicate.isString(name) ? Option.map(inspectCollection(type), (value) => [name, value] as const) : Option.none();
const inspectStructs = (members: readonly SchemaRepresentation.PropertySignature[]): Option.Option<Collection> =>
    Array.isReadonlyArrayNonEmpty(members) ? pipe(members.map(inspectStructField), Option.all, Option.map((entries) => Column.Collection.Structs({ members: Record.fromEntries(entries) }))) : Option.none();
const inspectCollection: (node: SchemaRepresentation.Representation) => Option.Option<Collection> = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<Option.Option<Collection>>(),
    Match.tag('String', (leaf) => Option.some(Column.Collection.Scalar({ kind: nodeChecks(leaf).has(SchemaRepresentation.isUUIDReviver.id) ? 'uuid' : 'text' }))),
    Match.tag('Boolean', () => Option.some(Column.Collection.Scalar({ kind: 'boolean' }))),
    Match.tag('BigInt', () => Option.some(Column.Collection.Scalar({ kind: 'integer' }))),
    Match.tag('Number', (leaf) => Option.some(Column.Collection.Scalar({ kind: nodeChecks(leaf).has(SchemaRepresentation.isIntReviver.id) ? 'integer' : 'real' }))),
    Match.when(instant, () => Option.some(Column.Collection.Scalar({ kind: 'instant' }))),
    Match.when(decimal, () => Option.some(Column.Collection.Scalar({ kind: 'decimal' }))),
    Match.tag('Arrays', ({ elements, rest }) => {
        if (!Array.isReadonlyArrayEmpty(elements) || !Predicate.isTupleOf(rest, 1)) {
            return Option.none();
        }
        const [item] = rest;
        return item._tag === 'Objects' && Array.isReadonlyArrayEmpty(item.indexSignatures) ? inspectStructs(item.propertySignatures) : Option.map(inspectCollection(item), (element) => Column.Collection.Array({ element }));
    }),
    Match.tag('Objects', ({ propertySignatures, indexSignatures }) =>
        Array.isReadonlyArrayEmpty(propertySignatures) && Predicate.isTupleOf(indexSignatures, 1) && indexSignatures[0].parameter._tag === 'String' ? Option.map(inspectCollection(indexSignatures[0].type), (value) => Column.Collection.Map({ value })) : Option.none(),
    ),
    Match.orElse(() => Option.none<Collection>()),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Column };
