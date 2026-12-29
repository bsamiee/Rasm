import { Array, BigDecimal, BigInt, Chunk, Data, Effect, Function, HashSet, Match, Option, Order, Predicate, Record, Result, Schema, SchemaAST, SchemaGetter, SchemaIssue, SchemaParser, SchemaRepresentation, SchemaTransformation, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Limits {
    readonly minimum: { readonly value: unknown; readonly exclusive: boolean } | undefined;
    readonly maximum: { readonly value: unknown; readonly exclusive: boolean } | undefined;
    readonly step: number | undefined;
}

type Options = readonly { readonly value: string; readonly title: string }[];

type Control = Data.TaggedEnum<{
    Text: { readonly secret: boolean; readonly limits: Limits };
    Number: { readonly limits: Limits };
    Instant: { readonly limits: Limits };
    Flag: object;
    File: object;
    Choice: { readonly options: Options };
    Choices: { readonly options: Options; readonly limits: Limits };
    List: { readonly item: RecordFields[string]; readonly limits: Limits };
    Record: { readonly fields: RecordFields };
    Union: { readonly tag: string; readonly cases: Record.ReadonlyRecord<string, RecordFields> };
    Opaque: object;
}>;
const Control = Data.taggedEnum<Control>();

type RecordFields<Row = Record.ReadonlyRecord<string, unknown>> = {
    readonly [K in keyof Row & string]-?: {
        readonly name: K;
        readonly title: string;
        readonly description: string | undefined;
        readonly required: boolean;
        readonly control: Control;
        readonly options: readonly { readonly value: unknown; readonly label: string }[];
        readonly text: Schema.Codec<Row[K], Schema.StringTree>;
    };
};

interface Texts {
    readonly title?: string;
    readonly description?: string;
    readonly options?: Record.ReadonlyRecord<string, string>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NODES]

const makeCodec = (ast: SchemaAST.AST) => Schema.make<Schema.Codec<unknown, Schema.StringTree>>(ast);

const isDeclaredAs =
    (...kinds: readonly { readonly id: string }[]) =>
    (ast: SchemaAST.AST): ast is SchemaAST.Declaration => {
        const representation = ast.annotations?.['representation'];
        return SchemaAST.isDeclaration(ast) && Predicate.hasProperty(representation, 'id') && kinds.some(({ id }) => id === representation.id);
    };

const isOption = isDeclaredAs(SchemaRepresentation.OptionReviver);

const isRecord = (node: SchemaAST.AST): node is SchemaAST.Objects => SchemaAST.isObjects(node) && node.indexSignatures.length === 0;

const unwrapType = Function.memoize((ast: SchemaAST.AST): SchemaAST.AST =>
    Match.value(ast.encoding === undefined ? ast : SchemaAST.toType(ast)).pipe(
        Match.withReturnType<SchemaAST.AST>(),
        Match.tag('Suspend', ({ thunk }) => unwrapType(thunk())),
        Match.when(isOption, (option) => (option.typeParameters[0] === undefined ? option : unwrapType(option.typeParameters[0]))),
        Match.tag('Union', ({ types, options }) => {
            const members = types.filter(Predicate.not(Predicate.or(SchemaAST.isNull, SchemaAST.isUndefined)));
            return Predicate.isTupleOf(members, 1) ? unwrapType(members[0]) : new SchemaAST.Union(members, options);
        }),
        Match.orElse(Function.identity<SchemaAST.AST>),
    ),
);

const readPropertyTypes = ({ propertySignatures }: SchemaAST.Objects): Record.ReadonlyRecord<string, SchemaAST.AST> => Record.fromEntries(propertySignatures.flatMap(({ name, type }) => (Predicate.isString(name) ? [[name, type] as const] : [])));

// --- [TITLES]

const annotationsOf = Function.memoize((ast: SchemaAST.AST) => {
    const node = unwrapType(ast);
    const entries = (node === ast ? [ast] : [ast, node]).flatMap(({ annotations, checks = [], context }) => [context?.annotations, ...checks.toReversed().map((check) => check.annotations), annotations]);
    const read = (key: 'title' | 'description') => entries.map((annotations) => annotations?.[key]).find(Predicate.isString);
    return { title: read('title'), description: read('description') };
});

const formatTitle = String.noCase({
    transform: (word, index) => {
        const text = word === word.toUpperCase() ? word : word.toLowerCase();
        return index === 0 ? String.capitalize(text) : text;
    },
});

const readOptions = (node: SchemaAST.AST): Option.Option<Options> =>
    Match.value(node).pipe(
        Match.withReturnType<Option.Option<Options>>(),
        Match.tag('Literal', (literal) => Option.some([{ value: `${literal.literal}`, title: annotationsOf(literal).title ?? `${literal.literal}` }])),
        Match.tag('Enum', ({ enums }) => Option.some(enums.map(([name, value]) => ({ value: `${value}`, title: formatTitle(name) })))),
        Match.tag('Union', ({ types }) => Option.map(Option.all(types.map(readOptions)), Array.flatten)),
        Match.orElse(() => Option.none()),
    );

// --- [LIMITS]

const listFilters = (checks: readonly SchemaAST.Check<unknown>[] = []): readonly SchemaAST.Filter<unknown>[] => checks.flatMap((check) => Match.valueTags(check, { Filter: (filter) => [filter], FilterGroup: (group) => listFilters(group.checks) }));

const readMultipleOf = Schema.decodeUnknownOption(SchemaRepresentation.isMultipleOfReviver.payloadSchema);

const selectGreatest = <A>(values: readonly A[], order: Order.Order<A>): A | undefined => (Array.isReadonlyArrayNonEmpty(values) ? Array.max(values, order) : undefined);

const readLimits = (node: SchemaAST.AST): Limits => {
    const annotations = listFilters(node.checks).flatMap((check) => Array.fromNullishOr(check.annotations));
    const constraints = annotations.flatMap(({ arbitraryConstraint }): readonly Schema.Annotations.ToArbitrary.FilterConstraint[] => Array.fromNullishOr(arbitraryConstraint));
    const value = constraints.find(({ order }) => order !== undefined)?.order ?? Order.mapInput(Order.Number, Number);
    const elements = SchemaAST.isArrays(node) && node.elements.length > 0 ? [{ value: node.elements.length, exclusive: false }] : [];
    const least = constraints.flatMap(({ minimum, minLength, minCodePoints, minSize, exclusiveMinimum = false }) => Array.fromNullishOr(minimum ?? minLength ?? minCodePoints ?? minSize).map((bound) => ({ value: bound, exclusive: exclusiveMinimum })));
    const most = constraints.flatMap(({ maximum, maxLength, maxCodePoints, maxSize, exclusiveMaximum = false }) => Array.fromNullishOr(maximum ?? maxLength ?? maxCodePoints ?? maxSize).map((bound) => ({ value: bound, exclusive: exclusiveMaximum })));
    const multiples = annotations.flatMap(({ representation }) => (representation?.id === SchemaRepresentation.isMultipleOfReviver.id ? Option.toArray(readMultipleOf(representation.payload)) : []));
    const steps = [...(constraints.some(({ number }) => number === 'integer') ? [BigDecimal.fromBigInt(1n)] : []), ...multiples.map(({ divisor }) => BigDecimal.fromNumberUnsafe(divisor))];
    const step = Array.match(steps, {
        onEmpty: Function.constUndefined,
        onNonEmpty: (divisors) => {
            const scale = Array.max(
                Array.map(divisors, (multiple) => multiple.scale),
                Order.Number,
            );
            const multiple = Array.reduce(divisors, 1n, (result, divisor) => BigInt.lcm(result, BigDecimal.scale(divisor, scale).value));
            return BigDecimal.toNumberUnsafe(BigDecimal.make(multiple, scale));
        },
    });
    return { minimum: selectGreatest([...elements, ...least], Order.Struct({ value, exclusive: Order.Boolean })), maximum: selectGreatest(most, Order.Struct({ value: Order.flip(value), exclusive: Order.Boolean })), step };
};

// --- [CONTROLS]

const makeRecordText = (types: Record.ReadonlyRecord<string, SchemaAST.AST>): Schema.Codec<unknown, Schema.StringTree> => {
    const omitted = Record.filter(types, SchemaAST.isOptional);
    const texts = Record.map(types, (type) => (SchemaAST.isLiteral(type) && !SchemaAST.isOptional(type) ? Schema.toCodecStringTree(makeCodec(SchemaAST.toType(type))) : Schema.suspend(() => makeText(type)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('')))));
    return Schema.Struct(texts).pipe(Schema.decodeTo(Schema.Record(Schema.String, Schema.Unknown), { decode: SchemaGetter.transform((row) => Record.filter(row, (value, name) => value !== undefined || !Record.has(omitted, name))), encode: SchemaGetter.transform((row) => Record.map(texts, (_, name) => row[name])) }));
};

const isTyped = Function.flow(SchemaAST.toEncoded, unwrapType, Predicate.or(SchemaAST.isString, SchemaAST.isTemplateLiteral));

const readNode = Function.memoize((ast: SchemaAST.AST) => {
    const node = unwrapType(ast);
    const limits = readLimits(node);
    const schema = makeCodec(node);
    const deriveText = () =>
        Result.getOrElse(
            Result.try(() => Schema.toCodecStringTree(Schema.toType(schema))),
            () => schema,
        );
    const describeTyped = (control?: Control) => {
        const text = isTyped(ast) ? makeCodec(ast) : deriveText();
        return { control: control ?? (isTyped(text.ast) ? Control.Text({ secret: false, limits }) : Control.Opaque()), text };
    };
    const describeList = (item: SchemaAST.AST) => Option.match(readOptions(unwrapType(item)), { onNone: () => Control.List({ item: describeField('item', item), limits }), onSome: (options) => Control.Choices({ options, limits }) });
    return Match.value(node).pipe(
        Match.withReturnType<{ readonly control: Control; readonly text: Schema.Codec<unknown, Schema.StringTree> }>(),
        Match.when(isRecord, (record) => {
            const types = readPropertyTypes(record);
            return { control: Control.Record({ fields: describeFields(types) }), text: makeRecordText(types) };
        }),
        Match.tag('Arrays', ({ elements, rest: [item, ...others] }) => (item !== undefined && others.length === 0 && elements.every((element) => element === item) ? { control: describeList(item), text: Schema.Array(Schema.suspend(() => makeText(item))) } : describeTyped())),
        Match.when(isDeclaredAs(SchemaRepresentation.ChunkReviver, SchemaRepresentation.HashSetReviver, SchemaRepresentation.ReadonlySetReviver), ({ typeParameters: [item = node] }) => ({ control: describeList(item), text: deriveText() })),
        Match.when(isDeclaredAs(SchemaRepresentation.DateReviver, SchemaRepresentation.DateTimeUtcReviver, SchemaRepresentation.DateTimeZonedReviver), () => describeTyped(Control.Instant({ limits }))),
        Match.when(isDeclaredAs(SchemaRepresentation.FileReviver), () => describeTyped(Control.File())),
        Match.when(isDeclaredAs(SchemaRepresentation.RedactedReviver), ({ typeParameters: [value = node] }) => describeTyped(Control.Text({ secret: true, limits: readLimits(unwrapType(value)) }))),
        Match.tag('Boolean', () => ({ control: Control.Flag(), text: deriveText() })),
        Match.tag('Number', () => describeTyped(Control.Number({ limits }))),
        Match.tag('Literal', 'Enum', 'Union', (choice) => Option.match(readOptions(choice), { onNone: () => Option.getOrElse(readCases(choice), describeTyped), onSome: (options) => ({ control: Control.Choice({ options }), text: deriveText() }) })),
        Match.orElse(() => describeTyped()),
    );
});

const readCases = (node: SchemaAST.AST) => {
    const types = SchemaAST.isUnion(node) ? node.types : [];
    const records = types.map(unwrapType).filter(isRecord).map(readPropertyTypes);
    return Array.findFirst(Record.keys(records[0] ?? {}), (tag) => {
        const literals = records.flatMap((record) => {
            const type = record[tag];
            return type !== undefined && SchemaAST.isLiteral(type) ? [`${type.literal}`] : [];
        });
        return new Set(literals).size === types.length ? Option.some({ control: Control.Union({ tag, cases: Record.fromEntries(Array.zipWith(literals, records, (literal, record) => [literal, describeFields(Record.remove(record, tag))] as const)) }), text: Schema.Union(records.map(makeRecordText)) }) : Option.none();
    });
};

// --- [TEXT]

const readBlank = Function.memoize((ast: SchemaAST.AST): Result.Result<unknown, SchemaIssue.Issue> => {
    const node = unwrapType(ast);
    const absence = SchemaAST.isOptional(ast) ? Option.some(undefined) : Array.findFirst([undefined, null, ...(SchemaAST.isDeclaration(ast) ? [Option.none(), Chunk.empty(), HashSet.empty(), new Set()] : ['', []])], Schema.is(Schema.toType(makeCodec(ast))));
    const refusing = SchemaAST.isString(node) || SchemaAST.isArrays(node) ? listFilters(node.checks).find((check) => check.run(SchemaAST.isArrays(node) ? [] : '', node, {}) !== undefined) : undefined;
    return Result.fromOption(absence, () => new SchemaIssue.MissingKey({ messageMissingKey: refusing?.annotations?.message ?? 'Expected a value', ...ast.context?.annotations }));
});

const makeText = Function.memoize((ast: SchemaAST.AST): Schema.Codec<unknown, Schema.StringTree> => {
    const { text } = readNode(ast);
    const codec: Schema.Codec<unknown, unknown> = isOption(ast) && text.ast !== ast ? text.pipe(Schema.decodeTo(Schema.Option(Schema.toType(text)), SchemaTransformation.optionFromUndefinedOr<unknown>())) : text;
    const decode = SchemaParser.decodeUnknownEffect(codec);
    const encode = SchemaParser.encodeUnknownEffect(codec);
    const answers = Schema.Unknown.pipe(
        Schema.decodeTo(Schema.UndefinedOr(Schema.toType(makeCodec(ast))), {
            decode: SchemaGetter.transformEffect((answer, options) => (answer === '' || answer === undefined ? Effect.fromResult(readBlank(ast)) : decode(answer, options))),
            encode: SchemaGetter.transformEffect((value, options) => (Predicate.isNullish(value) || (Option.isOption(value) && Option.isNone(value)) ? Effect.succeed('') : encode(value, options))),
        }),
    );
    return makeCodec(answers.ast);
});

// --- [FIELDS]

const choices = Function.memoize((field: Pick<RecordFields[string], 'control' | 'text'>) => {
    const { control } = field;
    const read = (options: Options) => {
        const multiple = control._tag === 'Choices';
        const decode = Schema.decodeUnknownOption(field.text);
        return options.flatMap(({ value, title }) => Option.toArray(decode(multiple ? [value] : value)).flatMap((item) => (multiple && Predicate.isIterable(item) ? [...item] : [item]).map((option) => ({ value: option, label: title }))));
    };
    return 'options' in control ? read(control.options) : [];
});

const describeField = <K extends string>(name: K, ast: SchemaAST.AST, { title = annotationsOf(ast).title ?? formatTitle(name), description = annotationsOf(ast).description, options }: Texts = {}): RecordFields<Record.ReadonlyRecord<K, unknown>>[K] => ({
    name,
    title,
    description,
    get required() {
        return Result.isFailure(readBlank(ast));
    },
    get control() {
        const { control } = readNode(ast);
        return options !== undefined && 'options' in control ? { ...control, options: control.options.map((option) => ({ ...option, title: options[option.value] ?? option.title })) } : control;
    },
    get options() {
        return choices(this);
    },
    get text() {
        return makeText(ast);
    },
});

const describeFields = (types: Record.ReadonlyRecord<string, SchemaAST.AST>): RecordFields => Record.map(types, (type, name) => describeField(name, type));

function RecordFields<const F extends Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>>(schema: { readonly fields: F }, texts?: { readonly [K in keyof F]?: Texts }): RecordFields<Schema.Struct.Type<F>>;
function RecordFields({ fields }: { readonly fields: Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>> }, texts: Record.ReadonlyRecord<string, Texts | undefined> = {}): RecordFields {
    return Record.map(fields, ({ ast }, name) => describeField(name, ast, texts[name]));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecordFields };
