import { Array, Data, Function, Match, Option, Predicate, Record, Schema, SchemaAST, SchemaRepresentation, Tuple } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const storage = { text: 'string', uuid: 'string', json: 'string', instant: 'string', decimal: 'string', integer: 'number', real: 'number', boolean: 'number', blob: 'bytes' } as const;
const textEncodedKinds: ReadonlySet<Kind> = new Set(['instant', 'decimal', 'integer', 'real']);

const declaredKinds: ReadonlyMap<string, Kind> = new Map([
    [SchemaRepresentation.DateReviver.id, 'instant'],
    [SchemaRepresentation.DateTimeUtcReviver.id, 'instant'],
    [SchemaRepresentation.BigDecimalReviver.id, 'decimal'],
    [SchemaRepresentation.Uint8ArrayReviver.id, 'blob'],
]);

const asciiCheckIds: ReadonlySet<string> = new Set(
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

const boundedIds: ReadonlySet<string> = new Set([SchemaRepresentation.isIntReviver.id, SchemaRepresentation.isFiniteReviver.id]);
const caseRevivers = { lower: SchemaRepresentation.isLowercasedReviver, upper: SchemaRepresentation.isUppercasedReviver };

const rangeRevivers = {
    number: [SchemaRepresentation.isGreaterThanReviver, SchemaRepresentation.isGreaterThanOrEqualToReviver, SchemaRepresentation.isLessThanReviver, SchemaRepresentation.isLessThanOrEqualToReviver, SchemaRepresentation.isBetweenReviver],
    bigint: [SchemaRepresentation.isGreaterThanBigIntReviver, SchemaRepresentation.isGreaterThanOrEqualToBigIntReviver, SchemaRepresentation.isLessThanBigIntReviver, SchemaRepresentation.isLessThanOrEqualToBigIntReviver, SchemaRepresentation.isBetweenBigIntReviver],
    date: [SchemaRepresentation.isGreaterThanDateReviver, SchemaRepresentation.isGreaterThanOrEqualToDateReviver, SchemaRepresentation.isLessThanDateReviver, SchemaRepresentation.isLessThanOrEqualToDateReviver, SchemaRepresentation.isBetweenDateReviver],
    codePoints: [SchemaRepresentation.isMinCodePointsReviver, SchemaRepresentation.isMaxCodePointsReviver, SchemaRepresentation.isBetweenCodePointsReviver],
    length: [SchemaRepresentation.isMinLengthReviver, SchemaRepresentation.isMaxLengthReviver, SchemaRepresentation.isBetweenLengthReviver],
} satisfies Record.ReadonlyRecord<string, readonly Range[]>;

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = keyof typeof storage;
type ColumnSchema = Schema.ConstraintCodec<unknown, string | number | Uint8Array | ArrayBuffer | readonly number[] | null>;

type Generated = Data.TaggedEnum<{
    Path: { readonly from: string; readonly path: Array.NonEmptyReadonlyArray<string>; readonly jsonPath: string };
    Where: { readonly where: readonly { readonly column: string; readonly negated: boolean; readonly values: Option.Option<Array.NonEmptyReadonlyArray<string | number>> }[] };
}>;

type Collection = Data.TaggedEnum<{ Scalar: { readonly kind: Kind }; Array: { readonly element: Collection }; Map: { readonly value: Collection }; Structs: { readonly members: Record.ReadonlyRecord<string, Collection> } }>;
type Limit = number | bigint | Date;
type Range = Pick<SchemaRepresentation.FilterReviver<Partial<Record.ReadonlyRecord<'minimum' | 'maximum' | 'minCodePoints' | 'maxCodePoints' | 'minLength' | 'maxLength', Limit | undefined> & Record.ReadonlyRecord<'exclusiveMinimum' | 'exclusiveMaximum', Limit | true | undefined>>>, 'id' | 'payloadSchema'>;

class Column extends Data.Class<{
    readonly name: string;
    readonly schema: ColumnSchema;
    readonly kind: Kind;
    readonly collection: Option.Option<Collection>;
    readonly stringEncoded: boolean;
    readonly ascii: boolean;
    readonly findings: readonly ('mixed' | 'unbounded')[];
    readonly nullable: boolean;
    readonly literals: readonly (string | number)[];
    readonly bounds: readonly Data.TaggedEnum<{ Compare: { readonly op: '>' | '>=' | '<' | '<='; readonly value: Limit; readonly subject: 'value' | 'codePoints' }; MultipleOf: { readonly divisor: number }; Cased: { readonly case: keyof typeof caseRevivers } }>[];
    readonly default: Option.Option<string | number>;
    readonly generated: Option.Option<Generated>;
    readonly renamedFrom: Option.Option<string>;
    readonly generation: number;
    readonly retype: boolean;
}> {
    static readonly Generated = Data.taggedEnum<Generated>();
    static readonly Collection = Data.taggedEnum<Collection>();
    static readonly Bound = Data.taggedEnum<Column['bounds'][number]>();

    static readonly infer = (schema: ColumnSchema) => {
        const encodedMembers = represent(schema.ast);
        const values = encodedMembers.filter(({ _tag }) => _tag !== 'Null');
        const nullable = values.length < encodedMembers.length;
        const unwrappedMembers = represent(SchemaAST.toType(schema.ast)).flatMap((node) => (nullable && node._tag === 'Declaration' && node.representation?.id === SchemaRepresentation.OptionReviver.id ? node.typeParameters.flatMap(flatten) : [node].filter(({ _tag }) => !nullable || _tag !== 'Null')));
        const encodedKind = unify(values);
        const decodedKind = unify(unwrappedMembers);
        const isPlainText = encodedKind !== 'json' && Array.isReadonlyArrayNonEmpty(values) && values.every(Predicate.isTagged('String'));
        const kind = (isPlainText && textEncodedKinds.has(decodedKind)) || (encodedKind === 'integer' && decodedKind === 'boolean') ? decodedKind : encodedKind;
        const stringEncoded = isPlainText && storage[kind] === 'number';
        const encodedChecks = Option.toArray(onlyElement(values)).flatMap(checks);
        const decodedChecks = Option.toArray(onlyElement(unwrappedMembers)).flatMap(checks);
        const numberChecks = stringEncoded ? decodedChecks : encodedChecks;
        const ascii = Array.isReadonlyArrayNonEmpty(values) && values.every((node) => (node._tag === 'String' ? checks(node).some(({ id }) => asciiCheckIds.has(id)) : Array.isReadonlyArrayNonEmpty(members(node)) && members(node).every(isAsciiText)));
        const findings = {
            mixed: new Set(values.flatMap(identify).map((member) => storage[member])).size > 1,
            unbounded: (stringEncoded ? unwrappedMembers : values).some((node) => members(node).some((member) => Predicate.isNumber(member) && !Number.isFinite(member)) || (node._tag === 'Number' && !checks(node).some(({ id }) => boundedIds.has(id)))),
        };
        return {
            schema,
            kind,
            collection: (kind === 'json' ? onlyElement(unwrappedMembers) : Option.none()).pipe(Option.flatMap(collection), Option.filter(Predicate.not(Column.Collection.$is('Scalar')))),
            stringEncoded,
            ascii,
            findings: Record.keys(findings).filter((refusal) => findings[refusal]),
            nullable,
            literals: kind !== 'boolean' && values.every((node) => Array.isReadonlyArrayNonEmpty(members(node))) ? Array.dedupe(values.flatMap(members).filter(Predicate.or(Predicate.isString, Predicate.isNumber))) : [],
            bounds: Array.dedupe([
                ...Match.value(kind).pipe(
                    Match.withReturnType<readonly Column['bounds'][number][]>(),
                    Match.when('integer', () => [
                        ...toCompareBounds(numberChecks, rangeRevivers.number, 'value'),
                        ...toCompareBounds(decodedChecks, rangeRevivers.bigint, 'value'),
                        ...decodePayloads(numberChecks, SchemaRepresentation.isMultipleOfReviver)
                            .filter(({ divisor }) => Number.isSafeInteger(divisor) && divisor > 0)
                            .map(Column.Bound.MultipleOf),
                    ]),
                    Match.when('real', () => toCompareBounds(numberChecks, rangeRevivers.number, 'value')),
                    Match.when('instant', () => toCompareBounds(decodedChecks, rangeRevivers.date, 'value')),
                    Match.when('text', () => [...toCompareBounds(encodedChecks, rangeRevivers.codePoints, 'codePoints'), ...toCompareBounds(encodedChecks, rangeRevivers.length, 'codePoints').filter((bound) => ascii || (bound.op === '>=' && bound.value === 1))]),
                    Match.orElse(() => []),
                ),
                ...Record.keys(caseRevivers)
                    .filter((key) => encodedChecks.some(({ id }) => id === caseRevivers[key].id))
                    .map((key) => Column.Bound.Cased({ case: key })),
            ]),
        };
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAsciiText = Schema.is(Schema.String.check(Schema.isAscii()));
const flatten = (node: SchemaRepresentation.Representation): readonly SchemaRepresentation.Representation[] => (node._tag === 'Union' ? node.types.flatMap(flatten) : [node]);
const represent = (ast: SchemaAST.AST) => flatten(SchemaRepresentation.toRepresentation(ast, { referencePolicy: Function.constUndefined }).representation);
const onlyElement = <A>(nodes: readonly A[]) => Option.liftPredicate(nodes, Predicate.isTupleOf(1)).pipe(Option.map(Array.headNonEmpty));
const checks = (node: SchemaRepresentation.Representation | SchemaRepresentation.Check): readonly SchemaRepresentation.RepresentationAnnotation[] => ('checks' in node ? node.checks.flatMap((check: SchemaRepresentation.Check) => [...Array.fromNullishOr(check.representation), ...checks(check)]) : []);

const members = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<readonly SchemaAST.LiteralValue[]>(),
    Match.tag('Literal', ({ literal }) => [literal]),
    Match.tag('Enum', ({ enums }) => enums.map(Tuple.get(1))),
    Match.orElse(() => []),
);

const identify = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<readonly Kind[]>(),
    Match.when({ _tag: 'String', content: { mediaType: 'application/json' } }, () => ['json']),
    Match.tag('String', (node) => [checks(node).some(({ id }) => id === SchemaRepresentation.isUUIDReviver.id) ? 'uuid' : 'text']),
    Match.tag('Number', (node) => [checks(node).some(({ id }) => id === SchemaRepresentation.isIntReviver.id) ? 'integer' : 'real']),
    Match.tag('TemplateLiteral', () => ['text']),
    Match.tag('BigInt', () => ['integer']),
    Match.tag('Boolean', () => ['boolean']),
    Match.whenOr({ _tag: 'Declaration', annotations: { expected: ArrayBuffer.name } }, { _tag: 'Arrays', elements: Array.isReadonlyArrayEmpty }, () => ['blob']),
    Match.tag('Declaration', ({ representation }) => Array.fromNullishOr(representation).flatMap(({ id }) => Array.fromNullishOr(declaredKinds.get(id)))),
    Match.orElse((node) =>
        members(node).map((member) =>
            Match.value(member).pipe(
                Match.withReturnType<Kind>(),
                Match.when(Number.isSafeInteger, () => 'integer'),
                Match.when(Predicate.isNumber, () => 'real'),
                Match.orElse(() => 'text'),
            ),
        ),
    ),
);

const unify = (nodes: readonly SchemaRepresentation.Representation[]) => {
    const bigints = nodes.filter(Predicate.isTagged('BigInt')).length;
    const kinds = bigints === 0 || bigints === nodes.length ? Array.dedupe(nodes.flatMap(identify)) : [];
    const numeric = Array.isReadonlyArrayNonEmpty(kinds) && kinds.every((kind) => kind === 'integer' || kind === 'real');
    return Option.getOrElse(onlyElement(kinds), (): Kind => (numeric ? 'real' : 'text'));
};

const decodePayloads = <P>(annotations: readonly SchemaRepresentation.RepresentationAnnotation[], { id, payloadSchema }: Pick<SchemaRepresentation.FilterReviver<P>, 'id' | 'payloadSchema'>): readonly P[] =>
    annotations.filter((annotation) => annotation.id === id).flatMap(({ payload }) => Option.toArray(Schema.decodeOption(Schema.toCodecJson(payloadSchema))(payload)));

const isLimit = Predicate.or(Predicate.isNumber, Predicate.or(Predicate.isBigInt, Predicate.isDate));

const toCompareBounds = (annotations: readonly SchemaRepresentation.RepresentationAnnotation[], revivers: readonly Range[], subject: 'value' | 'codePoints') =>
    revivers
        .flatMap((reviver) => decodePayloads(annotations, reviver))
        .flatMap(({ exclusiveMinimum, exclusiveMaximum, ...range }) => [
            ...Option.toArray(Array.findFirst([exclusiveMinimum, range.minimum, range.minCodePoints, range.minLength], isLimit)).map((limit) => Column.Bound.Compare({ op: exclusiveMinimum === undefined ? '>=' : '>', value: limit, subject })),
            ...Option.toArray(Array.findFirst([exclusiveMaximum, range.maximum, range.maxCodePoints, range.maxLength], isLimit)).map((limit) => Column.Bound.Compare({ op: exclusiveMaximum === undefined ? '<=' : '<', value: limit, subject })),
        ]);

const collection = (node: SchemaRepresentation.Representation): Option.Option<Collection> =>
    Match.value(node).pipe(
        Match.tag('Arrays', ({ elements, rest }) => (Array.isReadonlyArrayEmpty(elements) ? Option.flatMap(onlyElement(rest), toArrayCollection) : Option.none())),
        Match.tag('Objects', ({ propertySignatures, indexSignatures }) =>
            onlyElement(indexSignatures).pipe(
                Option.filter(({ parameter }) => Array.isReadonlyArrayEmpty(propertySignatures) && parameter._tag === 'String'),
                Option.flatMap(({ type }) => collection(type)),
                Option.map((value) => Column.Collection.Map({ value })),
            ),
        ),
        Match.tag('String', 'Number', 'BigInt', 'Boolean', 'Declaration', (leaf) => Option.map(Array.head(identify(leaf).filter((kind) => kind !== 'blob')), (kind) => Column.Collection.Scalar({ kind: kind === 'json' ? 'text' : kind }))),
        Match.orElse(() => Option.none()),
    );

const toArrayCollection = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.withReturnType<Option.Option<Collection>>(),
    Match.when({ _tag: 'Objects', indexSignatures: Array.isReadonlyArrayEmpty }, ({ propertySignatures }) =>
        Option.all(propertySignatures.map(({ isOptional, name, type }) => (isOptional ? Option.none() : Option.all([Option.liftPredicate(name, Predicate.isString), collection(type)])))).pipe(
            Option.filter((entries) => Array.isReadonlyArrayNonEmpty(entries)),
            Option.map((entries) => Column.Collection.Structs({ members: Record.fromEntries(entries) })),
        ),
    ),
    Match.orElse((item) => Option.map(collection(item), (inner) => Column.Collection.Array({ element: inner }))),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Column };
