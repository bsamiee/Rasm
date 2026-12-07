import { Array, Boolean, Data, Filter, Function, Match, Option, Predicate, pipe, Record, Schema, SchemaAST, SchemaGetter, SchemaRepresentation, Struct, Tuple } from 'effect';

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
    Structs: { readonly members: Record.ReadonlyRecord<string, Collection> };
}>;
type Limit = number | bigint | Date;
type RangePayload = Partial<Record.ReadonlyRecord<'minimum' | 'maximum' | 'minCodePoints' | 'maxCodePoints' | 'minLength' | 'maxLength', Limit | undefined>> & Partial<Record.ReadonlyRecord<'exclusiveMinimum' | 'exclusiveMaximum', Limit | true | undefined>>;
type CheckMap = ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const emptyChecks: CheckMap = new Map();
const isNull = Filter.tagged<SchemaRepresentation.Representation>()('Null');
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
    // --- [CONSTRUCTORS]

    static readonly Generated = Data.taggedEnum<Generated>();
    static readonly Collection = Data.taggedEnum<Collection>();
    static readonly Bound = Data.taggedEnum<Column['bounds'][number]>();
    static readonly make = (
        name: string,
        schema: ColumnSchema,
        options: { readonly default?: Exclude<ColumnSchema['Encoded'], Uint8Array | ArrayBuffer | readonly number[]> | undefined; readonly generated?: Generated | undefined; readonly renamedFrom?: string | undefined; readonly generation?: number | undefined; readonly retype?: boolean | undefined } = {},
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

    // --- [SCHEMAS]

    static readonly Bytes = Schema.Union([Schema.Uint8Array, Schema.instanceOf(ArrayBuffer, { expected: 'ArrayBuffer' }), Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 0xff })))]).pipe(
        Schema.decodeTo(Schema.Uint8Array, { decode: SchemaGetter.transform((bytes) => (Predicate.isUint8Array(bytes) ? bytes : new Uint8Array(bytes))), encode: SchemaGetter.passthroughSubtype() }),
    );
    static readonly Uuid = Schema.String.check(Schema.isUUID(7), Schema.isLowercased());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const flattenUnion = (node: SchemaRepresentation.Representation): readonly SchemaRepresentation.Representation[] => (node._tag === 'Union' ? node.types.flatMap(flattenUnion) : [node]);
const represent = (ast: SchemaAST.AST): readonly SchemaRepresentation.Representation[] => flattenUnion(SchemaRepresentation.toRepresentation(ast, { referencePolicy: Function.constUndefined }).representation);
const expandCheck = (check: SchemaRepresentation.Check): readonly SchemaRepresentation.Check[] => (check._tag === 'FilterGroup' ? [check, ...check.checks.flatMap(expandCheck)] : [check]);
const nodeChecks = (node: SchemaRepresentation.Representation | undefined): CheckMap => (node === undefined || node._tag === 'Reference' || Array.isReadonlyArrayEmpty(node.checks) ? emptyChecks : Map.groupBy(Array.flatMapNullishOr(node.checks.flatMap(expandCheck), Struct.get('representation')), Struct.get('id')));
const isUint8Array = (node: SchemaRepresentation.Representation): boolean => node._tag === 'Declaration' && node.representation?.id === SchemaRepresentation.Uint8ArrayReviver.id;
const isBlobNode = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.when(isUint8Array, Function.constTrue),
    Match.tag('Declaration', ({ annotations }) => annotations?.['expected'] === 'ArrayBuffer'),
    Match.tag('Arrays', ({ elements, rest }) => Array.isReadonlyArrayEmpty(elements) && Predicate.isTupleOf(rest, 1) && rest[0]._tag === 'Number' && nodeChecks(rest[0]).has(SchemaRepresentation.isIntReviver.id)),
    Match.orElse(Function.constFalse),
);
const isAsciiNode = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.tag('String', (node) => !asciiIds.isDisjointFrom(nodeChecks(node))),
    Match.tag('Literal', ({ literal }) => isAsciiText(literal)),
    Match.tag('Enum', ({ enums }) => Array.isReadonlyArrayNonEmpty(enums) && enums.every(([, member]) => isAsciiText(member))),
    Match.orElse(Function.constFalse),
);
const allTagged = <T extends SchemaRepresentation.Representation['_tag']>(nodes: readonly SchemaRepresentation.Representation[], tag: T) => Array.isReadonlyArrayNonEmpty(nodes) && nodes.every(Predicate.isTagged(tag));
const singleNode = (nodes: readonly SchemaRepresentation.Representation[]) => (Predicate.isTupleOf(nodes, 1) ? Array.headNonEmpty(nodes) : undefined);
const compileReviver = <P>({ id, payloadSchema }: Pick<SchemaRepresentation.FilterReviver<P>, 'id' | 'payloadSchema'>) => {
    const decode = Schema.decodeResult(Schema.toCodecJson(payloadSchema));
    return { id, decode: ({ payload }: SchemaRepresentation.RepresentationAnnotation) => decode(payload) };
};
const revivers = {
    number: [SchemaRepresentation.isGreaterThanReviver, SchemaRepresentation.isGreaterThanOrEqualToReviver, SchemaRepresentation.isLessThanReviver, SchemaRepresentation.isLessThanOrEqualToReviver, SchemaRepresentation.isBetweenReviver].map(compileReviver<RangePayload>),
    bigint: [SchemaRepresentation.isGreaterThanBigIntReviver, SchemaRepresentation.isGreaterThanOrEqualToBigIntReviver, SchemaRepresentation.isLessThanBigIntReviver, SchemaRepresentation.isLessThanOrEqualToBigIntReviver, SchemaRepresentation.isBetweenBigIntReviver].map(compileReviver<RangePayload>),
    date: [SchemaRepresentation.isGreaterThanDateReviver, SchemaRepresentation.isGreaterThanOrEqualToDateReviver, SchemaRepresentation.isLessThanDateReviver, SchemaRepresentation.isLessThanOrEqualToDateReviver, SchemaRepresentation.isBetweenDateReviver].map(compileReviver<RangePayload>),
    codePoints: [SchemaRepresentation.isMinCodePointsReviver, SchemaRepresentation.isMaxCodePointsReviver, SchemaRepresentation.isBetweenCodePointsReviver].map(compileReviver<RangePayload>),
    length: [SchemaRepresentation.isMinLengthReviver, SchemaRepresentation.isMaxLengthReviver, SchemaRepresentation.isBetweenLengthReviver].map(compileReviver<RangePayload>),
    multipleOf: [compileReviver(SchemaRepresentation.isMultipleOfReviver)],
} as const;
const runRevivers = <P>(compiled: readonly ReturnType<typeof compileReviver<P>>[], checks: CheckMap) => (checks.size === 0 ? [] : compiled.flatMap(({ id, decode }) => Array.filterMap(checks.get(id) ?? [], decode)));
const boundsFromRanges = (subject: 'value' | 'codePoints', ranges: readonly RangePayload[]) =>
    ranges.flatMap(({ minimum, maximum, minCodePoints, maxCodePoints, minLength, maxLength, exclusiveMinimum, exclusiveMaximum }) => {
        const lower = exclusiveMinimum === undefined || exclusiveMinimum === true ? (minimum ?? minCodePoints ?? minLength) : exclusiveMinimum;
        const upper = exclusiveMaximum === undefined || exclusiveMaximum === true ? (maximum ?? maxCodePoints ?? maxLength) : exclusiveMaximum;
        return [...(lower === undefined ? [] : [Column.Bound.Compare({ op: exclusiveMinimum === undefined ? '>=' : '>', value: lower, subject })]), ...(upper === undefined ? [] : [Column.Bound.Compare({ op: exclusiveMaximum === undefined ? '<=' : '<', value: upper, subject })])];
    });
const literalKind = (value: unknown): string =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, () => 'string'),
        Match.when(Predicate.isNumber, () => 'number'),
        Match.when(Predicate.isBoolean, () => 'boolean'),
        Match.when(Predicate.isBigInt, () => 'bigint'),
        Match.when(Predicate.isSymbol, () => 'symbol'),
        Match.orElse(() => 'object'),
    );
const classifyEncoding = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<readonly string[]>(),
    Match.tag('Literal', ({ literal }) => [literalKind(literal)]),
    Match.tag('Enum', ({ enums }) => enums.map(([, member]) => literalKind(member))),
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
const inspectArrayCollection = (elements: readonly unknown[], rest: readonly SchemaRepresentation.Representation[]): Option.Option<Collection> =>
    Boolean.match(Array.isReadonlyArrayEmpty(elements) && Predicate.isTupleOf(rest, 1), {
        onFalse: Option.none,
        onTrue: () =>
            Option.fromUndefinedOr(rest[0]).pipe(
                Option.flatMap((item) =>
                    Boolean.match(item._tag === 'Objects' && Array.isReadonlyArrayEmpty(item.indexSignatures), {
                        onFalse: () => Option.map(inspectCollection(item), (element) => Column.Collection.Array({ element })),
                        onTrue: () =>
                            item._tag === 'Objects' && Array.isReadonlyArrayNonEmpty(item.propertySignatures)
                                ? pipe(
                                      item.propertySignatures.map(({ isOptional, name, type }) => (Predicate.isString(name) && !isOptional ? Option.map(inspectCollection(type), (value) => [name, value] as const) : Option.none())),
                                      Option.all,
                                      Option.map((entries) => Column.Collection.Structs({ members: Record.fromEntries(entries) })),
                                  )
                                : Option.none(),
                    }),
                ),
            ),
    });
const inspectCollection: (node: SchemaRepresentation.Representation) => Option.Option<Collection> = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<Option.Option<Collection>>(),
    Match.tag('String', (leaf) => Option.some(Column.Collection.Scalar({ kind: nodeChecks(leaf).has(SchemaRepresentation.isUUIDReviver.id) ? 'uuid' : 'text' }))),
    Match.tag('Boolean', () => Option.some(Column.Collection.Scalar({ kind: 'boolean' }))),
    Match.tag('BigInt', () => Option.some(Column.Collection.Scalar({ kind: 'integer' }))),
    Match.tag('Number', (leaf) => Option.some(Column.Collection.Scalar({ kind: nodeChecks(leaf).has(SchemaRepresentation.isIntReviver.id) ? 'integer' : 'real' }))),
    Match.when(instant, () => Option.some(Column.Collection.Scalar({ kind: 'instant' }))),
    Match.when(decimal, () => Option.some(Column.Collection.Scalar({ kind: 'decimal' }))),
    Match.tag('Arrays', ({ elements, rest }) => inspectArrayCollection(elements, rest)),
    Match.tag('Objects', ({ propertySignatures, indexSignatures }) =>
        Array.isReadonlyArrayEmpty(propertySignatures) && Predicate.isTupleOf(indexSignatures, 1) && indexSignatures[0].parameter._tag === 'String' ? Option.map(inspectCollection(indexSignatures[0].type), (value) => Column.Collection.Map({ value })) : Option.none(),
    ),
    Match.orElse(() => Option.none<Collection>()),
);
const extractBounds = (encodedChecks: CheckMap, decodedChecks: CheckMap, stringEncoded: boolean, ascii: boolean, kind: Kind) => {
    const numberChecks = stringEncoded ? decodedChecks : encodedChecks;
    const kindBounds = Match.value(kind).pipe(
        Match.withReturnType<readonly Column['bounds'][number][]>(),
        Match.literals({
            integer: () => [
                ...boundsFromRanges('value', [...runRevivers(revivers.number, numberChecks), ...runRevivers(revivers.bigint, decodedChecks)]),
                ...runRevivers(revivers.multipleOf, numberChecks)
                    .filter(({ divisor }) => Number.isSafeInteger(divisor) && divisor > 0)
                    .map(Column.Bound.MultipleOf),
            ],
            real: () => boundsFromRanges('value', runRevivers(revivers.number, numberChecks)),
            instant: () => boundsFromRanges('value', runRevivers(revivers.date, decodedChecks)),
            text: () => {
                const lengths = runRevivers(revivers.length, encodedChecks);
                const lengthRanges: readonly RangePayload[] = ascii ? lengths : lengths.filter(({ minLength, minimum }) => (minLength ?? minimum) === 1).map(Function.constant({ minLength: 1 }));
                return boundsFromRanges('codePoints', [...runRevivers(revivers.codePoints, encodedChecks), ...lengthRanges]);
            },
        }),
        Match.orElse(Array.empty<Column['bounds'][number]>),
    );
    return Array.dedupe([...kindBounds, ...(encodedChecks.has(SchemaRepresentation.isLowercasedReviver.id) ? [Column.Bound.Cased({ case: 'lower' })] : []), ...(encodedChecks.has(SchemaRepresentation.isUppercasedReviver.id) ? [Column.Bound.Cased({ case: 'upper' })] : [])]);
};
const unwrapDecoded = (ast: SchemaAST.AST, nullable: boolean): readonly SchemaRepresentation.Representation[] => {
    const raw = represent(SchemaAST.toType(ast));
    return Boolean.match(nullable, {
        onFalse: () => raw,
        onTrue: () => {
            const [nulls, values] = Array.partition(raw, isNull);
            const optionInner = Array.isReadonlyArrayEmpty(nulls) && Predicate.isTupleOf(values, 1) && values[0]._tag === 'Declaration' && values[0].representation?.id === SchemaRepresentation.OptionReviver.id && Predicate.isTupleOf(values[0].typeParameters, 1) ? values[0].typeParameters[0] : undefined;
            return optionInner === undefined ? values : flattenUnion(optionInner);
        },
    });
};
const inspectSchema = (ast: SchemaAST.AST) => {
    const [nulls, values] = Array.partition(represent(ast), isNull);
    const nullable = Array.isReadonlyArrayNonEmpty(nulls);
    const decoded = unwrapDecoded(ast, nullable);
    const singleValue = singleNode(values);
    const singleDecoded = singleNode(decoded);
    const encodedChecks = nodeChecks(singleValue);
    const decodedChecks = nodeChecks(singleDecoded);
    const isString = singleValue?._tag === 'String';
    const json = isString && singleValue.content?.mediaType === 'application/json';
    const plainStrings = !json && allTagged(values, 'String');
    const stringBigInts = plainStrings && allTagged(decoded, 'BigInt');
    const stringEncoded = stringBigInts || (plainStrings && allTagged(decoded, 'Number'));
    const boolean = allTagged(decoded, 'Boolean');
    const literalGroups = values.map(readLiteralMembers);
    const literals = boolean
        ? []
        : pipe(
              Option.all(literalGroups),
              Option.map((groups) => Array.dedupe(groups.flat().filter(Predicate.or(Predicate.isString, Predicate.isNumber)))),
              Option.getOrElse(Array.empty),
          );
    const numberChecks = (stringEncoded ? decoded : values).filter(Predicate.isTagged('Number')).map(nodeChecks);
    const memberNumbers = Array.getSomes(literalGroups).flat().filter(Predicate.isNumber);
    const numeric = Array.isReadonlyArrayNonEmpty(numberChecks) || (Array.isReadonlyArrayNonEmpty(literals) && literals.every(Predicate.isNumber));
    const integer = stringBigInts || (numeric && numberChecks.every((checks) => checks.has(SchemaRepresentation.isIntReviver.id)) && memberNumbers.every(Number.isSafeInteger));
    const kind = Match.value(isString ? singleDecoded : undefined).pipe(
        Match.withReturnType<Kind>(),
        Match.when(() => json, Function.constant('json')),
        Match.when(instant, Function.constant('instant')),
        Match.when(decimal, Function.constant('decimal')),
        Match.when(() => isString && encodedChecks.has(SchemaRepresentation.isUUIDReviver.id), Function.constant('uuid')),
        Match.when(() => boolean, Function.constant('boolean')),
        Match.when(() => integer, Function.constant('integer')),
        Match.when(() => numeric, Function.constant('real')),
        Match.when(() => values.some(isUint8Array) && values.every(isBlobNode), Function.constant('blob')),
        Match.orElse(Function.constant('text')),
    );
    const ascii = Array.isReadonlyArrayNonEmpty(values) && values.every(isAsciiNode);
    const flags = {
        mixed: new Set(values.flatMap(classifyEncoding)).size > 1,
        unbounded: !numberChecks.every((checks) => checks.has(SchemaRepresentation.isFiniteReviver.id) || checks.has(SchemaRepresentation.isIntReviver.id)) || !memberNumbers.every(Number.isFinite),
    };
    return {
        kind,
        collection: kind === 'json' && singleDecoded !== undefined ? Option.filter(inspectCollection(singleDecoded), Predicate.not(Column.Collection.$is('Scalar'))) : Option.none(),
        stringEncoded,
        ascii,
        refusals: Struct.keys(flags).filter((key) => flags[key]),
        nullable,
        literals,
        bounds: extractBounds(encodedChecks, decodedChecks, stringEncoded, ascii, kind),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Column };
