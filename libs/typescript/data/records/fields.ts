import { Array, Chunk, Data, Effect, Function, HashSet, Match, Option, Order, Predicate, Record, Result, Schema, SchemaAST, SchemaGetter, SchemaIssue, SchemaParser, SchemaRepresentation, SchemaTransformation, String } from 'effect';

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
    readonly [K in keyof Row & string]-?: { readonly name: K; readonly title: string; readonly description: string | undefined; readonly required: boolean; readonly control: Control; readonly text: Schema.Codec<Row[K], Schema.StringTree> };
};

interface Texts {
    readonly title?: string;
    readonly description?: string;
    readonly options?: Record.ReadonlyRecord<string, string>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NODES]

const codecOf = (ast: SchemaAST.AST) => Schema.make<Schema.Codec<unknown, Schema.StringTree>>(ast);

const isDeclaredAs =
    (...kinds: readonly { readonly id: string }[]) =>
    (ast: SchemaAST.AST): ast is SchemaAST.Declaration => {
        const representation = ast.annotations?.['representation'];
        return SchemaAST.isDeclaration(ast) && Predicate.hasProperty(representation, 'id') && kinds.some(({ id }) => id === representation.id);
    };

const isOption = isDeclaredAs(SchemaRepresentation.OptionReviver);

const isRecord = (node: SchemaAST.AST): node is SchemaAST.Objects => SchemaAST.isObjects(node) && node.indexSignatures.length === 0;

const present = (ast: SchemaAST.AST): SchemaAST.AST =>
    Match.value(ast.encoding === undefined ? ast : SchemaAST.toType(ast)).pipe(
        Match.withReturnType<SchemaAST.AST>(),
        Match.tag('Suspend', ({ thunk }) => present(thunk())),
        Match.when(isOption, (option) => option.typeParameters.map(present)[0] ?? option),
        Match.tag('Union', ({ types, options }) => {
            const [first, ...others] = types.filter(Predicate.not(Predicate.or(SchemaAST.isNull, SchemaAST.isUndefined)));
            return first === undefined || others.length > 0 ? new SchemaAST.Union([...Array.fromNullishOr(first), ...others], options) : present(first);
        }),
        Match.orElse(Function.identity<SchemaAST.AST>),
    );

const typesOf = ({ propertySignatures }: SchemaAST.Objects): Record.ReadonlyRecord<string, SchemaAST.AST> => Record.fromEntries(propertySignatures.flatMap(({ name, type }) => (Predicate.isString(name) ? [[name, type] as const] : [])));

// --- [TITLES]

const annotated = (key: 'title' | 'description', ast: SchemaAST.AST): string | undefined =>
    [ast, present(ast)]
        .flatMap(({ annotations, checks = [], context }) => [context?.annotations, ...checks.map((check) => check.annotations).toReversed(), annotations])
        .map((annotations) => annotations?.[key])
        .find(Predicate.isString);

const label = String.noCase({
    transform: (word, index) => {
        const cased = word === word.toUpperCase() ? word : word.toLowerCase();
        return index === 0 ? String.capitalize(cased) : cased;
    },
});

const optionsOf = (node: SchemaAST.AST): Option.Option<Options> =>
    Match.value(node).pipe(
        Match.withReturnType<Option.Option<Options>>(),
        Match.tag('Literal', (literal) => Option.some([{ value: `${literal.literal}`, title: annotated('title', literal) ?? `${literal.literal}` }])),
        Match.tag('Enum', ({ enums }) => Option.some(enums.map(([name, value]) => ({ value: `${value}`, title: label(name) })))),
        Match.tag('Union', ({ types }) => Option.map(Option.all(types.map(optionsOf)), Array.flatten)),
        Match.orElse(() => Option.none()),
    );

// --- [LIMITS]

const filtersOf = (checks: readonly SchemaAST.Check<unknown>[] = []): readonly SchemaAST.Filter<unknown>[] => checks.flatMap((check) => (check._tag === 'Filter' ? [check] : filtersOf(check.checks)));

const multipleOf = Schema.decodeUnknownOption(SchemaRepresentation.isMultipleOfReviver.payloadSchema);

const greatest = <A>(values: readonly A[], order: Order.Order<A>): A | undefined => (Array.isReadonlyArrayNonEmpty(values) ? Array.max(values, order) : undefined);

const limitsOf = (node: SchemaAST.AST): Limits => {
    const annotations = filtersOf(node.checks).flatMap((check) => Array.fromNullishOr(check.annotations));
    const constraints = annotations.flatMap(({ arbitraryConstraint }): readonly Schema.Annotations.ToArbitrary.FilterConstraint[] => Array.fromNullishOr(arbitraryConstraint));
    const value = constraints.find(({ order }) => order !== undefined)?.order ?? Order.mapInput(Order.Number, Number);
    const elements = SchemaAST.isArrays(node) && node.elements.length > 0 ? [{ value: node.elements.length, exclusive: false }] : [];
    const least = constraints.flatMap(({ minimum, minLength, minCodePoints, minSize, exclusiveMinimum = false }) => Array.fromNullishOr(minimum ?? minLength ?? minCodePoints ?? minSize).map((bound) => ({ value: bound, exclusive: exclusiveMinimum })));
    const most = constraints.flatMap(({ maximum, maxLength, maxCodePoints, maxSize, exclusiveMaximum = false }) => Array.fromNullishOr(maximum ?? maxLength ?? maxCodePoints ?? maxSize).map((bound) => ({ value: bound, exclusive: exclusiveMaximum })));
    const steps = [...constraints.flatMap(({ number }) => (number === 'integer' ? [1] : [])), ...annotations.flatMap(({ representation }) => Option.toArray(multipleOf(representation?.payload)).map(({ divisor }) => divisor))];
    return { minimum: greatest([...elements, ...least], Order.Struct({ value, exclusive: Order.Boolean })), maximum: greatest(most, Order.Struct({ value: Order.flip(value), exclusive: Order.Boolean })), step: greatest(steps, Order.Number) };
};

// --- [CONTROLS]

const textOfRecord = (record: SchemaAST.Objects): Schema.Codec<unknown, Schema.StringTree> => {
    const types = typesOf(record);
    const omitted = Record.filter(types, SchemaAST.isOptional);
    const texts = Record.map(types, (type) => (SchemaAST.isLiteral(type) && !SchemaAST.isOptional(type) ? Schema.toCodecStringTree(codecOf(SchemaAST.toType(type))) : Schema.suspend(() => textOf(type)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('')))));
    return Schema.Struct(texts).pipe(Schema.decodeTo(Schema.Record(Schema.String, Schema.Unknown), { decode: SchemaGetter.transform((row) => Record.filter(row, (value, name) => value !== undefined || !Record.has(omitted, name))), encode: SchemaGetter.transform((row) => Record.map(texts, (_, name) => row[name])) }));
};

const read = Function.memoize((ast: SchemaAST.AST) => {
    const node = present(ast);
    const limits = limitsOf(node);
    const isTyped = (codec: SchemaAST.AST) => Predicate.or(SchemaAST.isString, SchemaAST.isTemplateLiteral)(present(SchemaAST.toEncoded(codec)));
    const derived = () =>
        Result.getOrElse(
            Result.try(() => Schema.toCodecStringTree(Schema.toType(codecOf(node)))),
            () => codecOf(node),
        );
    const typed = (control?: Control) => {
        const text = isTyped(ast) ? codecOf(ast) : derived();
        return { control: control ?? (isTyped(text.ast) ? Control.Text({ secret: false, limits }) : Control.Opaque()), text };
    };
    const listed = (item: SchemaAST.AST) => Option.match(optionsOf(present(item)), { onNone: () => Control.List({ item: fieldOf('item', item), limits }), onSome: (options) => Control.Choices({ options, limits }) });
    return Match.value(node).pipe(
        Match.withReturnType<{ readonly control: Control; readonly text: Schema.Codec<unknown, Schema.StringTree> }>(),
        Match.when(isRecord, (record) => ({ control: Control.Record({ fields: fieldsOf(record) }), text: textOfRecord(record) })),
        Match.tag('Arrays', ({ elements, rest: [item, ...others] }) => (item !== undefined && others.length === 0 && elements.every((element) => element === item) ? { control: listed(item), text: Schema.Array(Schema.suspend(() => textOf(item))) } : typed())),
        Match.when(isDeclaredAs(SchemaRepresentation.ChunkReviver, SchemaRepresentation.HashSetReviver, SchemaRepresentation.ReadonlySetReviver), ({ typeParameters: [item = node] }) => ({ control: listed(item), text: derived() })),
        Match.when(isDeclaredAs(SchemaRepresentation.DateReviver, SchemaRepresentation.DateTimeUtcReviver, SchemaRepresentation.DateTimeZonedReviver), () => typed(Control.Instant({ limits }))),
        Match.when(isDeclaredAs(SchemaRepresentation.FileReviver), () => typed(Control.File())),
        Match.when(isDeclaredAs(SchemaRepresentation.RedactedReviver), ({ typeParameters: [value = node] }) => typed(Control.Text({ secret: true, limits: limitsOf(present(value)) }))),
        Match.tag('Boolean', () => ({ control: Control.Flag(), text: derived() })),
        Match.tag('Number', () => typed(Control.Number({ limits }))),
        Match.tag('Literal', 'Enum', 'Union', (choice) => Option.match(optionsOf(choice), { onNone: () => Option.getOrElse(casesOf(choice), typed), onSome: (options) => ({ control: Control.Choice({ options }), text: derived() }) })),
        Match.orElse(() => typed()),
    );
});

const casesOf = (node: SchemaAST.AST) => {
    const types = SchemaAST.isUnion(node) ? node.types : [];
    const records = types.map(present).filter(isRecord);
    const literalsOf = (name: string) => records.flatMap((record) => Array.fromNullishOr(typesOf(record)[name]).flatMap((type) => (SchemaAST.isLiteral(type) ? [`${type.literal}`] : [])));
    const names = records.slice(0, 1).flatMap((record) => Record.keys(typesOf(record)));
    return Option.map(
        Array.findFirst(names, (name) => new Set(literalsOf(name)).size === types.length),
        (tag) => ({
            control: Control.Union({
                tag,
                cases: Record.fromEntries(
                    Array.zip(
                        literalsOf(tag),
                        records.map((record) => Record.remove(fieldsOf(record), tag)),
                    ),
                ),
            }),
            text: Schema.Union(records.map(textOfRecord)),
        }),
    );
};

// --- [TEXT]

const blankOf = Function.memoize((ast: SchemaAST.AST): Result.Result<unknown, SchemaIssue.Issue> => {
    const node = present(ast);
    const absence = SchemaAST.isOptional(ast) ? Option.some(undefined) : Array.findFirst([undefined, null, ...(SchemaAST.isDeclaration(ast) ? [Option.none(), Chunk.empty(), HashSet.empty(), new Set()] : ['', []])], Schema.is(Schema.toType(codecOf(ast))));
    const refusing = SchemaAST.isString(node) || SchemaAST.isArrays(node) ? filtersOf(node.checks).find((check) => check.run(SchemaAST.isArrays(node) ? [] : '', node, {}) !== undefined) : undefined;
    return Result.fromOption(absence, () => new SchemaIssue.MissingKey({ messageMissingKey: refusing?.annotations?.message ?? 'Expected a value', ...ast.context?.annotations }));
});

const textOf = Function.memoize((ast: SchemaAST.AST): Schema.Codec<unknown, Schema.StringTree> => {
    const { text } = read(ast);
    const typed: Schema.Codec<unknown, unknown> = isOption(ast) && text.ast !== ast ? text.pipe(Schema.decodeTo(Schema.Option(Schema.toType(text)), SchemaTransformation.optionFromUndefinedOr<unknown>())) : text;
    const decode = SchemaParser.decodeUnknownEffect(typed);
    const encode = SchemaParser.encodeUnknownEffect(typed);
    const answers = Schema.Unknown.pipe(
        Schema.decodeTo(Schema.UndefinedOr(Schema.toType(codecOf(ast))), {
            decode: SchemaGetter.transformEffect((answer, options) => (answer === '' || answer === undefined ? Effect.fromResult(blankOf(ast)) : decode(answer, options))),
            encode: SchemaGetter.transformEffect((value, options) => (Predicate.isNullish(value) || (Option.isOption(value) && Option.isNone(value)) ? Effect.succeed('') : encode(value, options))),
        }),
    );
    return codecOf(answers.ast);
});

// --- [FIELDS]

const fieldOf = <K extends string>(name: K, ast: SchemaAST.AST, { title = annotated('title', ast) ?? label(name), description = annotated('description', ast), options = {} }: Texts = {}): RecordFields<Record.ReadonlyRecord<K, unknown>>[K] => ({
    name,
    title,
    description,
    get required() {
        return Result.isFailure(blankOf(ast));
    },
    get control() {
        const { control } = read(ast);
        return 'options' in control ? { ...control, options: control.options.map((option) => ({ ...option, title: options[option.value] ?? option.title })) } : control;
    },
    get text() {
        return textOf(ast);
    },
});

const fieldsOf = (record: SchemaAST.Objects): RecordFields => Record.map(typesOf(record), (type, name) => fieldOf(name, type));

function describe<const F extends Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>>(schema: { readonly fields: F }, texts?: { readonly [K in keyof F]?: Texts }): RecordFields<Schema.Struct.Type<F>>;
function describe({ fields }: { readonly fields: Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>> }, texts: Record.ReadonlyRecord<string, Texts | undefined> = {}): RecordFields {
    return Record.map(fields, ({ ast }, name) => fieldOf(name, ast, texts[name]));
}

const RecordFields = Object.assign(describe, { text: <S extends Schema.ConstraintCodec<unknown, unknown>>({ ast }: S) => Schema.make<Schema.Codec<S['Type'], Schema.StringTree>>(textOf(ast).ast) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecordFields };
