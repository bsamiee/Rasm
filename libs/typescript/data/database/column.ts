import { Array, Data, Filter, Function, Match, Option, Predicate, pipe, Record, Schema, SchemaAST, SchemaGetter, SchemaRepresentation, Struct, Tuple } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ColumnSchema = Schema.ConstraintCodec<unknown, string | number | Uint8Array | readonly number[] | null>;
type Kind = 'text' | 'uuid' | 'json' | 'instant' | 'integer' | 'decimal' | 'real' | 'boolean' | 'blob';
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
type Range = Readonly<Partial<Record<'minimum' | 'maximum' | 'minCodePoints' | 'maxCodePoints', Limit | undefined>>> & Readonly<Partial<Record<'exclusiveMinimum' | 'exclusiveMaximum', Limit | true | undefined>>>;
type CheckMap = ReadonlyMap<string, readonly SchemaRepresentation.RepresentationAnnotation[]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const instant = { _tag: 'Declaration', representation: { id: Match.is(SchemaRepresentation.DateReviver.id, SchemaRepresentation.DateTimeUtcReviver.id) } } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Default = Schema.Union([Schema.String, Schema.Finite]);
class Column extends Data.Class<{
    readonly name: string;
    readonly schema: ColumnSchema;
    readonly kind: Kind;
    readonly collection: Option.Option<Collection>;
    readonly textual: boolean;
    readonly ascii: boolean;
    readonly refusal: Option.Option<'unbounded' | 'mixed'>;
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
    static readonly Bytes = Schema.Union([Schema.Uint8Array, Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 0xff })))]).pipe(Schema.decodeTo(Schema.Uint8Array, { decode: SchemaGetter.transform((bytes) => new Uint8Array(bytes)), encode: SchemaGetter.passthroughSubtype() }));
    static readonly Uuid = Schema.String.check(Schema.isUUID(7), Schema.isLowercased());
    static readonly make = (
        name: string,
        schema: ColumnSchema,
        options: { readonly default?: Exclude<ColumnSchema['Encoded'], Uint8Array | readonly number[]> | undefined; readonly generated?: Generated | undefined; readonly renamedFrom?: string | undefined; readonly generation?: number | undefined; readonly retype?: boolean | undefined } = {},
    ) => {
        const [nulls, values] = partitionNulls(schema.ast);
        const [, decoded] = partitionNulls(SchemaAST.toType(schema.ast));
        const storedChecks = groupChecks(values);
        const typedChecks = groupChecks(decoded);
        const textual = Predicate.isTagged(values[0], 'String') && decoded.some(Predicate.or(Predicate.isTagged('Number'), Predicate.isTagged('BigInt')));
        const numberChecks = textual ? typedChecks : storedChecks;
        const encodings = values.flatMap(classifyEncoding);
        const boolean = decoded.some(Predicate.isTagged('Boolean'));
        const literals = boolean ? [] : Option.match(Option.all(values.map(readLiteralMembers)), { onNone: () => [], onSome: (groups) => Array.flatten(groups).filter(Predicate.or(Predicate.isString, Predicate.isNumber)) });
        const numeric = Array.isReadonlyArrayNonEmpty(literals) && literals.every(Predicate.isNumber);
        const integer = numberChecks.has(SchemaRepresentation.isIntReviver.id) || (numeric && literals.every(Number.isInteger));
        const finite = numberChecks.has(SchemaRepresentation.isFiniteReviver.id);
        const number = Predicate.isTagged(values[0], 'Number') || (textual && decoded.some(Predicate.isTagged('Number')));
        const kind = Match.value({ node: values[0], decoded: decoded[0], boolean, numeric, number, integer, uuid: storedChecks.has(SchemaRepresentation.isUUIDReviver.id) }).pipe(
            Match.withReturnType<Kind>(),
            Match.when({ node: { _tag: 'String', content: { mediaType: 'application/json' } } }, () => 'json'),
            Match.when({ node: { _tag: 'String' }, decoded: { _tag: 'BigInt' } }, () => 'integer'),
            Match.when({ node: { _tag: 'String' }, decoded: instant }, () => 'instant'),
            Match.when({ node: { _tag: 'String' }, decoded: { _tag: 'Declaration', representation: { id: SchemaRepresentation.BigDecimalReviver.id } } }, () => 'decimal'),
            Match.when({ node: { _tag: 'String' }, uuid: true }, () => 'uuid'),
            Match.when({ boolean: true }, () => 'boolean'),
            Match.whenOr({ number: true, integer: true }, { numeric: true, integer: true }, () => 'integer'),
            Match.whenOr({ number: true }, { numeric: true }, () => 'real'),
            Match.whenOr({ node: { _tag: 'Declaration' } }, { node: { _tag: 'Arrays' } }, () => 'blob'),
            Match.orElse(() => 'text'),
        );
        return new Column({
            name,
            schema,
            kind,
            collection: kind === 'json' && Predicate.isTupleOf(decoded, 1) ? Option.filter(inspectCollection(Array.headNonEmpty(decoded)), Predicate.not(Column.Collection.$is('Scalar'))) : Option.none(),
            textual,
            ascii: storedChecks.has(SchemaRepresentation.isAsciiReviver.id),
            refusal: Match.value({ mixed: new Set(encodings).size > 1, unbounded: number && !(finite || integer) }).pipe(
                Match.when({ mixed: true }, () => 'mixed' as const),
                Match.when({ unbounded: true }, () => 'unbounded' as const),
                Match.option,
            ),
            nullable: Array.isReadonlyArrayNonEmpty(nulls),
            literals,
            bounds: readBounds(numberChecks, storedChecks, typedChecks, integer),
            default: Schema.decodeUnknownOption(Default)(options.default),
            generated: Option.fromUndefinedOr(options.generated),
            renamedFrom: Option.fromUndefinedOr(options.renamedFrom),
            generation: options.generation ?? 0,
            retype: options.retype ?? false,
        });
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const flatten = (node: SchemaRepresentation.Representation): readonly SchemaRepresentation.Representation[] => (node._tag === 'Union' ? node.types.flatMap(flatten) : [node]);
const partitionNulls = (ast: SchemaAST.AST) => Array.partition(flatten(SchemaRepresentation.toRepresentation(ast, { referencePolicy: Function.constUndefined }).representation), Filter.tagged<SchemaRepresentation.Representation>()('Null'));
const expandChecks = (check: SchemaRepresentation.Check): readonly SchemaRepresentation.Check[] => (check._tag === 'FilterGroup' ? check.checks.flatMap(expandChecks) : [check]);
const groupChecks = (nodes: readonly SchemaRepresentation.Representation[]): CheckMap =>
    Map.groupBy(
        Array.flatMapNullishOr(
            nodes.flatMap((node) => (node._tag === 'Reference' ? [] : node.checks.flatMap(expandChecks))),
            Struct.get('representation'),
        ),
        Struct.get('id'),
    );
const compileRevivers = <P>(revivers: readonly Pick<SchemaRepresentation.FilterReviver<P>, 'id' | 'payloadSchema'>[]) => {
    const compiled = revivers.map(({ id, payloadSchema }) => {
        const decode = Schema.decodeOption(Schema.toCodecJson(payloadSchema));
        return { id, filter: Filter.fromPredicateOption(({ payload }: SchemaRepresentation.RepresentationAnnotation) => decode(payload)) };
    });
    return (checks: CheckMap) => (checks.size === 0 ? [] : compiled.flatMap(({ id, filter }) => Array.filterMap(checks.get(id) ?? [], filter)));
};
const formatRanges = (subject: 'value' | 'codePoints', ranges: readonly Range[]) =>
    ranges.flatMap(({ minimum, maximum, minCodePoints, maxCodePoints, exclusiveMinimum, exclusiveMaximum }) => {
        const lower = exclusiveMinimum === undefined || exclusiveMinimum === true ? (minimum ?? minCodePoints) : exclusiveMinimum;
        const upper = exclusiveMaximum === undefined || exclusiveMaximum === true ? (maximum ?? maxCodePoints) : exclusiveMaximum;
        return [...(lower === undefined ? [] : [Column.Bound.Compare({ op: exclusiveMinimum === undefined ? '>=' : '>', value: lower, subject })]), ...(upper === undefined ? [] : [Column.Bound.Compare({ op: exclusiveMaximum === undefined ? '<=' : '<', value: upper, subject })])];
    });
const readBounds = (() => {
    const readNumberRanges = compileRevivers<Range>([SchemaRepresentation.isGreaterThanReviver, SchemaRepresentation.isGreaterThanOrEqualToReviver, SchemaRepresentation.isLessThanReviver, SchemaRepresentation.isLessThanOrEqualToReviver, SchemaRepresentation.isBetweenReviver]);
    const readCodePointRanges = compileRevivers<Range>([SchemaRepresentation.isMinCodePointsReviver, SchemaRepresentation.isMaxCodePointsReviver, SchemaRepresentation.isBetweenCodePointsReviver]);
    const readBigIntRanges = compileRevivers<Range>([SchemaRepresentation.isGreaterThanBigIntReviver, SchemaRepresentation.isGreaterThanOrEqualToBigIntReviver, SchemaRepresentation.isLessThanBigIntReviver, SchemaRepresentation.isLessThanOrEqualToBigIntReviver, SchemaRepresentation.isBetweenBigIntReviver]);
    const readDateRanges = compileRevivers<Range>([SchemaRepresentation.isGreaterThanDateReviver, SchemaRepresentation.isGreaterThanOrEqualToDateReviver, SchemaRepresentation.isLessThanDateReviver, SchemaRepresentation.isLessThanOrEqualToDateReviver, SchemaRepresentation.isBetweenDateReviver]);
    const readMultipleOf = compileRevivers([SchemaRepresentation.isMultipleOfReviver]);
    return (numberChecks: CheckMap, storedChecks: CheckMap, typedChecks: CheckMap, integer: boolean) => [
        ...formatRanges('value', readNumberRanges(numberChecks)),
        ...(integer ? readMultipleOf(numberChecks).map(Column.Bound.MultipleOf) : []),
        ...formatRanges('codePoints', readCodePointRanges(storedChecks)),
        ...formatRanges('value', [...readBigIntRanges(typedChecks), ...readDateRanges(typedChecks)]),
        ...(storedChecks.has(SchemaRepresentation.isLowercasedReviver.id) ? [Column.Bound.Cased({ case: 'lower' })] : []),
        ...(storedChecks.has(SchemaRepresentation.isUppercasedReviver.id) ? [Column.Bound.Cased({ case: 'upper' })] : []),
    ];
})();
const classifyEncoding = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.tag('Literal', ({ literal }) => [typeof literal]),
    Match.tag('Enum', ({ enums }) => enums.map(([, member]) => typeof member)),
    Match.tag('String', 'TemplateLiteral', () => ['string']),
    Match.tag('Number', () => ['number']),
    Match.tag('Declaration', 'Arrays', () => ['blob']),
    Match.orElse(({ _tag }): readonly string[] => [_tag]),
);
const readLiteralMembers = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.tag('Literal', ({ literal }) => [literal]),
    Match.tag('Enum', ({ enums }) => enums.map(Tuple.get(1))),
    Match.option,
);
const inspectCollection = (node: SchemaRepresentation.Representation): Option.Option<Collection> =>
    Match.value(node).pipe(
        Match.withReturnType<Option.Option<Collection>>(),
        Match.tag('String', () => Option.some(Column.Collection.Scalar({ kind: 'text' }))),
        Match.tag('Boolean', () => Option.some(Column.Collection.Scalar({ kind: 'boolean' }))),
        Match.tag('BigInt', () => Option.some(Column.Collection.Scalar({ kind: 'integer' }))),
        Match.tag('Number', (leaf) => Option.some(Column.Collection.Scalar({ kind: groupChecks([leaf]).has(SchemaRepresentation.isIntReviver.id) ? 'integer' : 'real' }))),
        Match.when(instant, () => Option.some(Column.Collection.Scalar({ kind: 'instant' }))),
        Match.when({ _tag: 'Arrays', elements: [], rest: [{ _tag: 'Objects', indexSignatures: [] }] }, ({ rest: [{ propertySignatures }] }) =>
            pipe(
                propertySignatures,
                Record.fromIterableWith((member) => [member.name.toString(), inspectCollection(member.type)]),
                Option.all,
                Option.map((members) => Column.Collection.Records({ members })),
            ),
        ),
        Match.when({ _tag: 'Arrays', elements: [], rest: [Match.any] }, ({ rest: [item] }) => Option.map(inspectCollection(item), (element) => Column.Collection.Array({ element }))),
        Match.when({ _tag: 'Objects', propertySignatures: [], indexSignatures: [{ parameter: { _tag: 'String' } }] }, ({ indexSignatures: [{ type }] }) => Option.map(inspectCollection(type), (value) => Column.Collection.Map({ value }))),
        Match.orElse(() => Option.none<Collection>()),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Column };
