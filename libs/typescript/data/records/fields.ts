import { Array, Data, Effect, Function, Match, Option, Order, Predicate, Record, Result, Schema, SchemaAST, SchemaGetter, SchemaIssue, SchemaParser, SchemaRepresentation, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Options = Array.NonEmptyReadonlyArray<{ readonly value: string; readonly title: string }>;

interface Limits {
    readonly minimum?: { readonly value: unknown; readonly exclusive: boolean };
    readonly maximum?: { readonly value: unknown; readonly exclusive: boolean };
    readonly step?: number;
}

type Control = Data.TaggedEnum<{
    Text: { readonly secret: boolean; readonly limits: Limits };
    Number: { readonly limits: Limits };
    Instant: { readonly limits: Limits };
    Flag: object;
    File: object;
    Choice: { readonly options: Options };
    Choices: { readonly options: Options; readonly limits: Limits };
    List: { readonly item: RecordFields<{ readonly item: unknown }>['item']; readonly limits: Limits };
    Record: { readonly fields: RecordFields<Record.ReadonlyRecord<string, unknown>> };
    Union: { readonly tag: string; readonly cases: Record.ReadonlyRecord<string, RecordFields<Record.ReadonlyRecord<string, unknown>>> };
    Opaque: object;
}>;
const Control = Data.taggedEnum<Control>();

type Text<A> = [A] extends [Option.Option<infer Held>] ? Text<Held> : [A] extends [string | number | bigint | boolean | null | undefined] ? string : [A] extends [readonly (infer Item)[] | null | undefined] ? readonly Text<Item>[] : Schema.StringTree;

type RecordFields<Row> = {
    readonly [K in keyof Row & string]-?: { readonly name: K; readonly title: string; readonly description: string | undefined; readonly required: boolean; readonly control: Control; readonly text: Schema.Codec<Row[K], Text<Row[K]>> };
};

interface Texts {
    readonly title?: string;
    readonly description?: string;
    readonly options?: Record.ReadonlyRecord<string, string>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

const represent = (ast: SchemaAST.AST) => SchemaRepresentation.toRepresentation(ast, { referencePolicy: Function.constUndefined }).representation;

const identify = (ast: SchemaAST.AST): string | undefined => {
    const node = represent(ast);
    return node._tag === 'Declaration' ? node.representation?.id : undefined;
};

const isOption = (ast: SchemaAST.AST) => identify(SchemaAST.toType(ast)) === SchemaRepresentation.OptionReviver.id;

const present = (ast: SchemaAST.AST): SchemaAST.AST =>
    Match.value(ast.encoding === undefined ? ast : SchemaAST.toType(ast)).pipe(
        Match.withReturnType<SchemaAST.AST>(),
        Match.tag('Suspend', ({ thunk }) => present(thunk())),
        Match.tag('Declaration', (node) => Option.match(Array.head(isOption(node) ? node.typeParameters : []), { onNone: () => node, onSome: present })),
        Match.tag('Union', (node) => {
            const [first = node, ...others] = node.types.filter(Predicate.not(Predicate.or(SchemaAST.isNull, SchemaAST.isUndefined)));
            return Array.match(others, { onEmpty: () => (first === node ? node : present(first)), onNonEmpty: () => new SchemaAST.Union([first, ...others], node.options) });
        }),
        Match.orElse(Function.identity<SchemaAST.AST>),
    );

const blankOf = (ast: SchemaAST.AST): Option.Option<unknown> => {
    const type = SchemaAST.toType(ast);
    const members = SchemaAST.isUnion(type) ? type.types : [];
    const meanings = [
        [isOption(ast), Option.none()],
        [SchemaAST.isOptional(ast) || members.some(SchemaAST.isUndefined), undefined],
        [members.some(SchemaAST.isNull), null],
        [Schema.is(Schema.make(type))(''), ''],
        [Schema.is(Schema.make(type))([]), []],
    ] as const;
    return Array.findFirst(meanings, ([applies, value]) => (applies ? Option.some(value) : Option.none()));
};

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

// --- [CONTROLS]

const filtersOf = (checks: readonly SchemaAST.Check<never>[] = []): readonly SchemaAST.Filter<never>[] => checks.flatMap((check) => (check._tag === 'Filter' ? [check] : filtersOf(check.checks)));

const multipleOf = Schema.decodeUnknownOption(SchemaRepresentation.isMultipleOfReviver.payloadSchema);

const limitsOf = ({ checks }: SchemaAST.AST): Limits => {
    const annotations = filtersOf(checks).flatMap((check) => Array.fromNullishOr(check.annotations));
    const constraints = annotations.flatMap(({ arbitraryConstraint }): readonly Schema.Annotations.ToArbitrary.FilterConstraint[] => Array.fromNullishOr(arbitraryConstraint));
    const value = constraints.find(({ order }) => order !== undefined)?.order ?? Order.mapInput(Order.Number, Number);
    const least = constraints.flatMap(({ minimum, minLength, minCodePoints, minSize, exclusiveMinimum = false }) => Array.fromNullishOr(minimum ?? minLength ?? minCodePoints ?? minSize).map((bound) => ({ value: bound, exclusive: exclusiveMinimum })));
    const most = constraints.flatMap(({ maximum, maxLength, maxCodePoints, maxSize, exclusiveMaximum = false }) => Array.fromNullishOr(maximum ?? maxLength ?? maxCodePoints ?? maxSize).map((bound) => ({ value: bound, exclusive: exclusiveMaximum })));
    const multiples = annotations.flatMap(({ representation }) => (representation?.id === SchemaRepresentation.isMultipleOfReviver.id ? Option.toArray(multipleOf(representation.payload)) : []));
    const step = Array.head([...multiples.map(({ divisor }) => divisor), ...constraints.flatMap(({ number }) => (number === 'integer' ? [1] : []))]);
    return {
        ...Array.match(least, { onEmpty: () => ({}), onNonEmpty: (bounds) => ({ minimum: Array.max(bounds, Order.Struct({ value, exclusive: Order.Boolean })) }) }),
        ...Array.match(most, { onEmpty: () => ({}), onNonEmpty: (bounds) => ({ maximum: Array.min(bounds, Order.Struct({ value, exclusive: Order.flip(Order.Boolean) })) }) }),
        ...Record.getSomes({ step }),
    };
};

const optionsOf = (ast: SchemaAST.AST): Option.Option<Options> =>
    Match.value(ast).pipe(
        Match.withReturnType<Option.Option<readonly Options[number][]>>(),
        Match.tag('Literal', (node) => Option.some([{ value: `${node.literal}`, title: annotated('title', node) ?? `${node.literal}` }])),
        Match.tag('Enum', ({ enums }) => Option.some(enums.map(([name, value]) => ({ value: `${value}`, title: label(name) })))),
        Match.tag('Union', ({ types }) => Option.map(Option.all(types.map(optionsOf)), Array.flatten)),
        Match.orElse(() => Option.none()),
        Option.flatMap((options) => (Array.isReadonlyArrayNonEmpty(options) ? Option.some(options) : Option.none())),
    );

const casesOf = (ast: SchemaAST.AST): Option.Option<Data.TaggedEnum.Value<Control, 'Union'>> => {
    const types = SchemaAST.isUnion(ast) ? ast.types : [];
    const records = types.map(present).filter(SchemaAST.isObjects);
    const literals = (tag: PropertyKey) => records.flatMap(({ propertySignatures }) => propertySignatures.flatMap(({ name, type }) => (name === tag && SchemaAST.isLiteral(type) && Predicate.isString(type.literal) ? [type.literal] : [])));
    const shared = records.length === types.length ? records.slice(0, 1).flatMap(({ propertySignatures }) => propertySignatures.map(({ name }) => name).filter(Predicate.isString)) : [];
    return Option.map(
        Array.findFirst(shared, (name) => Array.dedupe(literals(name)).length === types.length),
        (tag) =>
            Control.Union({
                tag,
                cases: Record.fromEntries(
                    Array.zip(
                        literals(tag),
                        records.map((record) => Record.remove(fieldsOf(record), tag)),
                    ),
                ),
            }),
    );
};

const itemsOf = ({ elements, rest }: SchemaAST.Arrays) => (elements.length === 0 && rest.length === 1 ? rest : []);

const listOf = (item: SchemaAST.AST, limits: Limits): Control => Option.match(optionsOf(present(item)), { onNone: () => Control.List({ item: fieldOf('item', item), limits }), onSome: (options) => Control.Choices({ options, limits }) });

const listed = (limits: Limits, items: readonly SchemaAST.AST[]) => Option.match(Array.head(items), { onNone: () => Control.Opaque(), onSome: (item) => listOf(item, limits) });

const instant = (limits: Limits) => Control.Instant({ limits });

const declarations: Record.ReadonlyRecord<string, (limits: Limits, parameters: readonly SchemaAST.AST[]) => Control> = {
    [SchemaRepresentation.ChunkReviver.id]: listed,
    [SchemaRepresentation.DateReviver.id]: instant,
    [SchemaRepresentation.DateTimeUtcReviver.id]: instant,
    [SchemaRepresentation.DateTimeZonedReviver.id]: instant,
    [SchemaRepresentation.FileReviver.id]: () => Control.File(),
    [SchemaRepresentation.HashSetReviver.id]: listed,
    [SchemaRepresentation.ReadonlySetReviver.id]: listed,
    [SchemaRepresentation.RedactedReviver.id]: (limits) => Control.Text({ secret: true, limits }),
};

const controlOf = Function.memoize((ast: SchemaAST.AST): Control => {
    const node = present(ast);
    const limits = limitsOf(node);
    return Match.value(node).pipe(
        Match.withReturnType<Control>(),
        Match.tag('Boolean', () => Control.Flag()),
        Match.tag('Number', () => Control.Number({ limits })),
        Match.tag('String', 'TemplateLiteral', 'BigInt', () => Control.Text({ secret: false, limits })),
        Match.tag('Arrays', (list) => listed(limits, itemsOf(list))),
        Match.when({ _tag: 'Objects', indexSignatures: Array.isReadonlyArrayEmpty }, (record) => Control.Record({ fields: fieldsOf(record) })),
        Match.tag('Literal', 'Enum', 'Union', (choice) =>
            Option.orElse(
                Option.map(optionsOf(choice), (options) => Control.Choice({ options })),
                () => casesOf(choice),
            ).pipe(Option.getOrElse(() => Control.Opaque())),
        ),
        Match.tag('Declaration', (declaration) => {
            const typed = Result.try(() => isText(SchemaAST.toEncoded(Schema.toCodecStringTree(Schema.make(declaration)).ast)));
            return declarations[identify(declaration) ?? '']?.(limits, declaration.typeParameters) ?? (Result.getOrElse(typed, Function.constFalse) ? Control.Text({ secret: false, limits }) : Control.Opaque());
        }),
        Match.orElse(() => Control.Opaque()),
    );
});

// --- [TEXT]

const isTyped: Predicate.Predicate<SchemaRepresentation.Representation> = Match.type<SchemaRepresentation.Representation>().pipe(
    Match.tag('String', ({ content }) => content === undefined),
    Match.tag('TemplateLiteral', Function.constTrue),
    Match.tag('Literal', ({ literal }) => Predicate.isString(literal)),
    Match.tag('Enum', ({ enums }) => enums.every(([, value]) => Predicate.isString(value))),
    Match.tag('Arrays', ({ elements, rest }) => [...elements.map(({ type }) => type), ...rest].every(isTyped)),
    Match.tag('Union', ({ types }) => types.filter(({ _tag }) => _tag !== 'Null' && _tag !== 'Undefined').every(isTyped)),
    Match.orElse(Function.constFalse),
);

const isText = (ast: SchemaAST.AST): boolean => isTyped(represent(ast));

const recordText = (node: SchemaAST.Objects): Schema.Codec<unknown, unknown> => {
    const properties = node.propertySignatures.flatMap(({ name, type }) => (Predicate.isString(name) ? [{ name, type }] : []));
    const omitted = new Set(properties.flatMap(({ name, type }) => (SchemaAST.isOptional(type) ? [name] : [])));
    const blanks = Record.fromEntries(properties.map(({ name }) => [name, undefined]));
    const texts = Record.fromEntries(properties.map(({ name, type }) => [name, SchemaAST.isLiteral(type) && isText(type) ? Schema.make<Schema.Codec<unknown, unknown>>(type) : Schema.suspend(() => textOf(type)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('')))]));
    return Schema.Struct(texts).pipe(
        Schema.decodeTo(Schema.make<Schema.Codec<Record.ReadonlyRecord<string, unknown>>>(SchemaAST.toType(node)), { decode: SchemaGetter.transform((row) => Record.filter(row, (value, name) => value !== undefined || !omitted.has(name))), encode: SchemaGetter.transform((row) => ({ ...blanks, ...row })) }),
    );
};

const leafText = (leaf: SchemaAST.AST): Schema.Codec<unknown, unknown> => Schema.toCodecStringTree(Schema.make<Schema.Codec<unknown>>(leaf));

const presentText = (node: SchemaAST.AST): Schema.Codec<unknown, unknown> =>
    Match.value(node).pipe(
        Match.withReturnType<Schema.Codec<unknown, unknown>>(),
        Match.when({ _tag: 'Objects', indexSignatures: Array.isReadonlyArrayEmpty }, recordText),
        Match.tag('Arrays', (list) => Option.match(Array.head(itemsOf(list)), { onNone: () => leafText(list), onSome: (item) => Schema.Array(Schema.suspend(() => textOf(item))).pipe(Schema.decodeTo(Schema.make<Schema.Codec<readonly unknown[]>>(SchemaAST.toType(list)))) })),
        Match.when(
            (union): union is SchemaAST.Union => Option.isSome(casesOf(union)),
            ({ types }) => Schema.Union(types.map((type) => presentText(present(type)))),
        ),
        Match.orElse(leafText),
    );

const typedText = (ast: SchemaAST.AST): Schema.Codec<unknown, unknown> => {
    const text = presentText(present(ast));
    return isOption(ast) ? text.pipe(Schema.decodeTo(Schema.Option(Schema.toType(text)), { decode: SchemaGetter.transform(Option.some), encode: SchemaGetter.transform(Option.getOrUndefined) })) : text;
};

const textOf = Function.memoize((ast: SchemaAST.AST): Schema.Codec<unknown, unknown> => {
    const typed = isText(ast) ? Schema.make<Schema.Codec<unknown, unknown>>(ast) : typedText(ast);
    const decode = SchemaParser.decodeUnknownEffect(typed);
    const encode = SchemaParser.encodeUnknownEffect(typed);
    const blank = Effect.mapError(Effect.fromOption(blankOf(ast)), () => new SchemaIssue.MissingKey({ messageMissingKey: 'Expected a value', ...ast.context?.annotations }));
    return Schema.Unknown.pipe(
        Schema.decodeTo(Schema.UndefinedOr(Schema.make<Schema.Codec<unknown>>(SchemaAST.toType(ast))), {
            decode: SchemaGetter.transformEffect((text, options) => (text === '' ? blank : decode(text, options))),
            encode: SchemaGetter.transformEffect((value, options) => (Predicate.isNullish(value) || (Option.isOption(value) && Option.isNone(value)) ? Effect.succeed('') : encode(value, options))),
        }),
    );
});

// --- [FIELDS]

const fieldOf = <A, K extends string>(name: K, ast: SchemaAST.AST, { title = annotated('title', ast) ?? label(name), description = annotated('description', ast), options = {} }: Texts = {}): RecordFields<Record.ReadonlyRecord<K, A>>[K] => ({
    name,
    title,
    description,
    required: Option.isNone(blankOf(ast)),
    get control() {
        const control = controlOf(ast);
        return 'options' in control ? { ...control, options: Array.map(control.options, (option) => ({ ...option, title: options[option.value] ?? option.title })) } : control;
    },
    get text() {
        return Schema.make<RecordFields<Record.ReadonlyRecord<K, A>>[K]['text']>(textOf(ast).ast);
    },
});

const fieldsOf = ({ propertySignatures }: SchemaAST.Objects): RecordFields<Record.ReadonlyRecord<string, unknown>> => Record.fromEntries(propertySignatures.flatMap(({ name, type }) => (Predicate.isString(name) ? [[name, fieldOf<unknown, string>(name, type)] as const] : [])));

function describe<const F extends Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>>(schema: { readonly fields: F }, texts?: { readonly [K in keyof F]?: Texts }): RecordFields<Schema.Struct.Type<F>>;
function describe({ fields }: { readonly fields: Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>> }, texts: Record.ReadonlyRecord<string, Texts | undefined> = {}): RecordFields<Record.ReadonlyRecord<string, unknown>> {
    return Record.map(fields, ({ ast }, name) => fieldOf<unknown, string>(name, ast, texts[name]));
}

const RecordFields = Object.assign(describe, { text: <S extends Schema.ConstraintCodec<unknown, unknown>>({ ast }: S) => Schema.make<Schema.Codec<S['Type'], Text<S['Type']>>>(textOf(ast).ast) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecordFields };
