import { Array, Data, Filter, Function, Match, Option, Predicate, pipe, Record, Schema, SchemaAST, SchemaGetter, SchemaRepresentation, Struct, Tuple } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ColumnSchema = Schema.ConstraintCodec<unknown, string | number | Uint8Array | readonly number[] | null>;
type Kind = 'text' | 'uuid' | 'json' | 'instant' | 'integer' | 'decimal' | 'real' | 'boolean' | 'blob';
type Refusal = 'unbounded' | 'mixed' | 'invalid';
type Generated = Data.TaggedEnum<{
    Path: { readonly from: string; readonly path: Array.NonEmptyReadonlyArray<string>; readonly jsonPath: string };
    Where: { readonly where: readonly { readonly column: string; readonly negated: boolean; readonly values: Option.Option<Array.NonEmptyReadonlyArray<string | number>> }[] };
}>;
type Collection = Data.TaggedEnum<{
    Scalar: { readonly kind: Kind };
    Array: { readonly element: Collection };
    Map: { readonly value: Collection };
    Records: { readonly members: Readonly<Record<string, Collection>> };
}>;
type Limit = number | bigint | Date;
type Range = Readonly<Partial<Record<'minimum' | 'maximum' | 'minCodePoints' | 'maxCodePoints' | 'minLength' | 'maxLength', Limit | undefined>>> & Readonly<Partial<Record<'exclusiveMinimum' | 'exclusiveMaximum', Limit | true | undefined>>>;
type CheckMap = ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const emptyChecks: CheckMap = new Map();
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
    readonly textual: boolean;
    readonly ascii: boolean;
    readonly refusals: readonly Refusal[];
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
    static readonly Bytes = Schema.Union([Schema.Uint8Array, Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 0xff })))]).pipe(
        Schema.decodeTo(Schema.Uint8Array, { decode: SchemaGetter.transform((bytes) => (Predicate.isUint8Array(bytes) ? bytes : new Uint8Array(bytes))), encode: SchemaGetter.passthroughSubtype() }),
    );
    static readonly Uuid = Schema.String.check(Schema.isUUID(7), Schema.isLowercased());
    static readonly make = (
        name: string,
        schema: ColumnSchema,
        options: { readonly default?: Exclude<ColumnSchema['Encoded'], Uint8Array | readonly number[]> | undefined; readonly generated?: Generated | undefined; readonly renamedFrom?: string | undefined; readonly generation?: number | undefined; readonly retype?: boolean | undefined } = {},
    ) => {
        const inspected = inspectSchema(schema.ast);
        const fallback = Match.value(options.default).pipe(
            Match.when(Predicate.isString, Function.identity<string>),
            Match.when(isFiniteNumber, (value) => (value === 0 ? 0 : value)),
            Match.option,
        );
        const invalidDefault = options.default !== undefined && !(options.default === null && inspected.nullable) && Option.isNone(fallback);
        return new Column({
            name,
            schema,
            ...inspected,
            refusals: invalidDefault ? [...inspected.refusals, 'invalid'] : inspected.refusals,
            default: fallback,
            generated: Option.fromUndefinedOr(options.generated),
            renamedFrom: Option.fromUndefinedOr(options.renamedFrom),
            generation: options.generation ?? 0,
            retype: options.retype ?? false,
        });
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const represent = (ast: SchemaAST.AST): readonly SchemaRepresentation.Representation[] => {
    const unwrap = (node: SchemaRepresentation.Representation): readonly SchemaRepresentation.Representation[] => (node._tag === 'Union' ? node.types.flatMap(unwrap) : [node]);
    return unwrap(SchemaRepresentation.toRepresentation(ast, { referencePolicy: Function.constUndefined }).representation);
};
const nodeChecks = (node: SchemaRepresentation.Representation | undefined): CheckMap => {
    if (node === undefined || node._tag === 'Reference' || Array.isReadonlyArrayEmpty(node.checks)) {
        return emptyChecks;
    }
    const expand = (check: SchemaRepresentation.Check): readonly SchemaRepresentation.Check[] => (check._tag === 'FilterGroup' ? [check, ...check.checks.flatMap(expand)] : [check]);
    return Map.groupBy(Array.flatMapNullishOr(node.checks.flatMap(expand), Struct.get('representation')), Struct.get('id'));
};
const isUint8Array = (node: SchemaRepresentation.Representation): boolean => node._tag === 'Declaration' && node.representation?.id === SchemaRepresentation.Uint8ArrayReviver.id;
const isBlobNode = (node: SchemaRepresentation.Representation): boolean => isUint8Array(node) || (node._tag === 'Arrays' && Array.isReadonlyArrayEmpty(node.elements) && Predicate.isTupleOf(node.rest, 1) && node.rest[0]._tag === 'Number' && nodeChecks(node.rest[0]).has(SchemaRepresentation.isIntReviver.id));
const isAsciiNode = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.tag('String', (node) =>
        nodeChecks(node)
            .keys()
            .some((id) => asciiIds.has(id)),
    ),
    Match.tag('Literal', ({ literal }) => Predicate.isString(literal) && isAsciiText(literal)),
    Match.tag('Enum', ({ enums }) => Array.isReadonlyArrayNonEmpty(enums) && enums.every(([, member]) => Predicate.isString(member) && isAsciiText(member))),
    Match.orElse(Function.constFalse),
);
const stringKind = (node: SchemaRepresentation.Representation | undefined, decoded: SchemaRepresentation.Representation | undefined, checks: CheckMap): Option.Option<Kind> => {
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
const inspectSchema = (ast: SchemaAST.AST) => {
    const [nulls, values] = Array.partition(represent(ast), Filter.tagged<SchemaRepresentation.Representation>()('Null'));
    const nullable = Array.isReadonlyArrayNonEmpty(nulls);
    const decoded = represent(SchemaAST.toType(ast)).filter((node) => !(nullable && node._tag === 'Null'));
    const singleValue = Predicate.isTupleOf(values, 1) ? Array.headNonEmpty(values) : undefined;
    const singleDecoded = Predicate.isTupleOf(decoded, 1) ? Array.headNonEmpty(decoded) : undefined;
    const storedChecks = nodeChecks(singleValue);
    const typedChecks = nodeChecks(singleDecoded);
    const allStrings = Array.isReadonlyArrayNonEmpty(values) && values.every(Predicate.isTagged('String'));
    const textualBigInts = allStrings && Array.isReadonlyArrayNonEmpty(decoded) && decoded.every(Predicate.isTagged('BigInt'));
    const textual = textualBigInts || (allStrings && Array.isReadonlyArrayNonEmpty(decoded) && decoded.every(Predicate.isTagged('Number')));
    const encodings = new Set(values.flatMap(classifyEncoding));
    const boolean = Array.isReadonlyArrayNonEmpty(decoded) && decoded.every(Predicate.isTagged('Boolean'));
    const literalGroups = values.map(readLiteralMembers);
    const literals = boolean ? [] : Option.match(Option.all(literalGroups), { onNone: () => [], onSome: (groups) => Array.dedupe(Array.flatten(groups).filter(Predicate.or(Predicate.isString, Predicate.isNumber))) });
    const numberChecksByNode = (textual ? decoded : values).filter(Predicate.isTagged('Number')).map(nodeChecks);
    const hasNumber = Array.isReadonlyArrayNonEmpty(numberChecksByNode);
    const memberNumbers = literalGroups.flatMap((group) => (Option.isSome(group) ? group.value.filter(Predicate.isNumber) : []));
    const isNumeric = hasNumber || (Array.isReadonlyArrayNonEmpty(literals) && literals.every(Predicate.isNumber));
    const integer = isNumeric && numberChecksByNode.every((checks) => checks.has(SchemaRepresentation.isIntReviver.id)) && memberNumbers.every(Number.isSafeInteger);
    const blob = values.some(isUint8Array) && values.every(isBlobNode);
    const ascii = Array.isReadonlyArrayNonEmpty(values) && values.every(isAsciiNode);
    const kind: Kind = Option.getOrElse(stringKind(singleValue, singleDecoded, storedChecks), () => {
        if (boolean) {
            return 'boolean';
        }
        if (textualBigInts || integer) {
            return 'integer';
        }
        if (isNumeric) {
            return 'real';
        }
        return blob ? 'blob' : 'text';
    });
    const unbounded = (hasNumber && !numberChecksByNode.every((checks) => checks.has(SchemaRepresentation.isFiniteReviver.id) || checks.has(SchemaRepresentation.isIntReviver.id))) || !memberNumbers.every(Number.isFinite);
    const refusals: readonly Refusal[] = [...(encodings.size > 1 ? (['mixed'] as const) : []), ...(unbounded ? (['unbounded'] as const) : [])];
    return {
        kind,
        collection: kind === 'json' && singleDecoded !== undefined ? Option.filter(inspectCollection(singleDecoded), Predicate.not(Column.Collection.$is('Scalar'))) : Option.none(),
        textual,
        ascii,
        refusals,
        nullable,
        literals,
        bounds: readBounds(storedChecks, typedChecks, textual, ascii, kind),
    };
};
const compileReviver = <P>({ id, payloadSchema }: Pick<SchemaRepresentation.FilterReviver<P>, 'id' | 'payloadSchema'>) => {
    const decode = Schema.decodeOption(Schema.toCodecJson(payloadSchema));
    return { id, filter: Filter.fromPredicateOption(({ payload }: SchemaRepresentation.RepresentationAnnotation) => decode(payload)) };
};
const revivers = {
    number: [SchemaRepresentation.isGreaterThanReviver, SchemaRepresentation.isGreaterThanOrEqualToReviver, SchemaRepresentation.isLessThanReviver, SchemaRepresentation.isLessThanOrEqualToReviver, SchemaRepresentation.isBetweenReviver].map(compileReviver<Range>),
    codePoints: [SchemaRepresentation.isMinCodePointsReviver, SchemaRepresentation.isMaxCodePointsReviver, SchemaRepresentation.isBetweenCodePointsReviver].map(compileReviver<Range>),
    length: [SchemaRepresentation.isMinLengthReviver, SchemaRepresentation.isMaxLengthReviver, SchemaRepresentation.isBetweenLengthReviver].map(compileReviver<Range>),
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
    ].map(compileReviver<Range>),
    multipleOf: [compileReviver(SchemaRepresentation.isMultipleOfReviver)],
} as const;
const runRevivers = <P>(compiled: readonly ReturnType<typeof compileReviver<P>>[], checks: CheckMap) => (checks.size === 0 ? [] : compiled.flatMap(({ id, filter }) => Array.filterMap(checks.get(id) ?? [], filter)));
const formatRanges = (subject: 'value' | 'codePoints', ranges: readonly Range[]) =>
    ranges.flatMap(({ minimum, maximum, minCodePoints, maxCodePoints, minLength, maxLength, exclusiveMinimum, exclusiveMaximum }) => {
        const lower = exclusiveMinimum === undefined || exclusiveMinimum === true ? (minimum ?? minCodePoints ?? minLength) : exclusiveMinimum;
        const upper = exclusiveMaximum === undefined || exclusiveMaximum === true ? (maximum ?? maxCodePoints ?? maxLength) : exclusiveMaximum;
        return [...(lower === undefined ? [] : [Column.Bound.Compare({ op: exclusiveMinimum === undefined ? '>=' : '>', value: lower, subject })]), ...(upper === undefined ? [] : [Column.Bound.Compare({ op: exclusiveMaximum === undefined ? '<=' : '<', value: upper, subject })])];
    });
const readBounds = (storedChecks: CheckMap, typedChecks: CheckMap, textual: boolean, ascii: boolean, kind: Kind) => {
    const numberChecks = textual ? typedChecks : storedChecks;
    const lengths = kind === 'text' ? runRevivers(revivers.length, storedChecks) : [];
    const lengthRanges: readonly Range[] = ascii ? lengths : lengths.filter(({ minLength, minimum }) => (minLength ?? minimum) === 1).map(() => ({ minLength: 1 }));
    return Array.dedupe([
        ...formatRanges('value', runRevivers(revivers.number, numberChecks)),
        ...(kind === 'integer'
            ? runRevivers(revivers.multipleOf, numberChecks)
                  .filter(({ divisor }) => Number.isSafeInteger(divisor) && divisor > 0)
                  .map(Column.Bound.MultipleOf)
            : []),
        ...(kind === 'text' ? formatRanges('codePoints', [...runRevivers(revivers.codePoints, storedChecks), ...lengthRanges]) : []),
        ...formatRanges('value', runRevivers(revivers.typed, typedChecks)),
        ...(storedChecks.has(SchemaRepresentation.isLowercasedReviver.id) ? [Column.Bound.Cased({ case: 'lower' })] : []),
        ...(storedChecks.has(SchemaRepresentation.isUppercasedReviver.id) ? [Column.Bound.Cased({ case: 'upper' })] : []),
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
const singleMember = <A>(fixed: readonly unknown[], items: readonly A[]): Option.Option<A> => (Array.isReadonlyArrayEmpty(fixed) && Predicate.isTupleOf(items, 1) ? Option.some(items[0]) : Option.none());
const inspectRecords = (members: readonly SchemaRepresentation.PropertySignature[]): Option.Option<Collection> =>
    Array.isReadonlyArrayNonEmpty(members)
        ? pipe(
              members.map(({ isOptional, name, type }) => (!isOptional && Predicate.isString(name) ? Option.map(inspectCollection(type), (value) => [name, value] as const) : Option.none())),
              Option.all,
              Option.map((entries) => Column.Collection.Records({ members: Record.fromEntries(entries) })),
          )
        : Option.none();
const inspectCollection: (node: SchemaRepresentation.Representation) => Option.Option<Collection> = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<Option.Option<Collection>>(),
    Match.tag('String', (leaf) => Option.some(Column.Collection.Scalar({ kind: nodeChecks(leaf).has(SchemaRepresentation.isUUIDReviver.id) ? 'uuid' : 'text' }))),
    Match.tag('Boolean', () => Option.some(Column.Collection.Scalar({ kind: 'boolean' }))),
    Match.tag('BigInt', () => Option.some(Column.Collection.Scalar({ kind: 'integer' }))),
    Match.tag('Number', (leaf) => Option.some(Column.Collection.Scalar({ kind: nodeChecks(leaf).has(SchemaRepresentation.isIntReviver.id) ? 'integer' : 'real' }))),
    Match.when(instant, () => Option.some(Column.Collection.Scalar({ kind: 'instant' }))),
    Match.when(decimal, () => Option.some(Column.Collection.Scalar({ kind: 'decimal' }))),
    Match.tag('Arrays', ({ elements, rest }) => {
        const item = singleMember(elements, rest);
        if (Option.isNone(item)) {
            return Option.none();
        }
        return item.value._tag === 'Objects' && Array.isReadonlyArrayEmpty(item.value.indexSignatures) ? inspectRecords(item.value.propertySignatures) : Option.map(inspectCollection(item.value), (element) => Column.Collection.Array({ element }));
    }),
    Match.tag('Objects', ({ propertySignatures, indexSignatures }) => {
        const index = singleMember(propertySignatures, indexSignatures);
        return Option.isSome(index) && index.value.parameter._tag === 'String' ? Option.map(inspectCollection(index.value.type), (value) => Column.Collection.Map({ value })) : Option.none();
    }),
    Match.orElse(() => Option.none<Collection>()),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Column };
