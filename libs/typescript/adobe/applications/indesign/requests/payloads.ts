import { Specifier } from '@rasm/object-model/specifier';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Array, type Brand, Effect, Match, Option, Predicate, Record, Schema, SchemaAST, Struct, UndefinedOr, identity } from 'effect';
import { Inspection } from '#/inspection/views';
import { preflight } from '#/preflight';
import { FindChangeMode } from '#/search/mode';

// --- [TYPES] ---------------------------------------------------------------------------

type Value<Leaf = Enumerated | Located> = Leaf | string | number | boolean | null | readonly Value<Leaf>[] | { readonly [field: string]: Value<Leaf> };
type DescriptionTree = string | { readonly _?: string | undefined; readonly $?: DescriptionTree | undefined; readonly [field: string]: DescriptionTree | undefined };
type RequestPayloads = { readonly [K in keyof typeof RequestPayloads]: (typeof RequestPayloads)[K]['Type'] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const GROUPS = {
    groups: 'ICU joining group or its Unicode alias (Beh, Farsi_Yeh), decoded where kashida reads it',
    except: 'Every joining group outside listed groups',
} as const satisfies DescriptionTree;
const SIDE_GROUPS = {
    _: 'Letter beside the place, any when absent',
    ...GROUPS,
} as const satisfies DescriptionTree;
const ELONGATED = {
    lower: 'Fewest extender advances per place, target at text stage',
    upper: 'Most extender advances per place',
    fractional: 'Extenders narrow to the exact length, whole extender advances when false',
    places: {
        _: 'Each word elongates at its lowest-rank matching letter pair: Uniscribe naskh priorities, then Syriac pairs from the word end to its midpoint, then from its start, when absent',
        $: {
            rank: 'Lower ranks take slack first, equal ranks share it by capacity',
            stage: 'text elongates before line breaking, line fits slack after line breaking',
            script: 'ISO 15924 code of the run script the place holds in (Syrc), every script when absent',
            before: SIDE_GROUPS,
            after: SIDE_GROUPS,
            next: {
                _: 'Letter following the pair in its join, End when the pair closes the join',
                Letter: { groups: GROUPS },
            },
            half: 'Half of the word holding the pair by letter count, the pair nearest that word edge first; any pair, the one nearest the word end first, when absent',
        },
    },
    limit: 'Most places per run at text stage, per run and rank at line stage, every fitting place when absent',
    words: 'Word space rank inside cursive runs, priority.word when absent',
} as const satisfies DescriptionTree;
const MARKS = {
    x: 'Em right of GDEF mark placement',
    y: 'Em away from base, down for marks below base',
} as const satisfies DescriptionTree;
const SETTINGS = {
    paragraph: {
        alignment: {
            Aligned: { side: 'CSS text-align side, left and right physical' },
            Justified: {
                last: 'CSS text-align-last, justified fills the measure',
                single: 'InDesign single word justification of a justified line holding one word',
            },
        },
        spacing: 'InDesign justification: word and letter ratios of the space advance, letter added between letters, glyph ratio of glyph width, min and max bounding justified paragraphs alone',
        kashida: {
            _: 'Tatweel elongates cursive runs by extender characters, Stretched by jalt alternates, then extenders',
            Tatweel: ELONGATED,
            Stretched: ELONGATED,
        },
        space: 'Paragraph space in output units, dropped at a column edge',
    },
    character: {
        size: 'Output units per em, 1 sets in em',
        smallCapScale: 'Size of synthesized small capitals over the size: InDesign Small Cap, 0.7 as Chrome',
        marks: MARKS,
        leading: {
            _: 'Normal takes the face ascender, descender, and line gap',
            Auto: { ratio: 'Line height over the size, CSS line-height <number>' },
            Fixed: { length: 'Line height in output units, CSS line-height <length>' },
            Extents: { ratio: 'Ratio over prior line descent plus current line ascent, marks included' },
        },
    },
} as const satisfies DescriptionTree;

// --- [OPERATIONS] ----------------------------------------------------------------------

const rebuildEncoding = (ast: SchemaAST.AST, map: (to: SchemaAST.AST) => SchemaAST.AST): SchemaAST.Encoding | undefined => (ast.encoding === undefined ? undefined : Array.map(ast.encoding, (link) => new SchemaAST.Link(map(link.to), link.transformation)));
const annotateAst = (ast: SchemaAST.AST, tree: DescriptionTree): SchemaAST.AST => {
    const branch: Exclude<DescriptionTree, string> = Predicate.isString(tree) ? { _: tree } : tree;
    const annotations = branch._ === undefined ? ast.annotations : { ...ast.annotations, description: branch._ };
    const encoding = rebuildEncoding(ast, (to) => annotateAst(to, tree));
    return Match.value(ast).pipe(
        Match.tag(
            'Objects',
            (node): SchemaAST.AST =>
                new SchemaAST.Objects(
                    node.propertySignatures.map((property) =>
                        Option.fromUndefinedOr(Predicate.isString(property.name) ? branch[property.name] : undefined).pipe(
                            Option.map((sub) => new SchemaAST.PropertySignature(property.name, annotateAst(property.type, sub))),
                            Option.getOrElse(() => property),
                        ),
                    ),
                    node.indexSignatures,
                    annotations,
                    node.checks,
                    encoding,
                    node.context,
                    node.encodingChecks,
                ),
        ),
        Match.tag(
            'Union',
            (node): SchemaAST.AST =>
                new SchemaAST.Union(
                    node.types.map((member) =>
                        annotateAst(
                            member,
                            Option.liftPredicate(member, SchemaAST.isObjects).pipe(
                                Option.flatMap((objectMember) => Array.findFirst(objectMember.propertySignatures, ({ name, type }) => (name === '_tag' && SchemaAST.isLiteral(type) && Predicate.isString(type.literal) ? Option.some(type.literal) : Option.none()))),
                                Option.flatMap((tag) => Option.fromUndefinedOr(branch[tag])),
                                Option.getOrElse(() => ({ ...branch, _: undefined })),
                            ),
                        ),
                    ),
                    node.options,
                    annotations,
                    node.checks,
                    encoding,
                    node.context,
                    node.encodingChecks,
                ),
        ),
        Match.tag('Arrays', (node): SchemaAST.AST =>
            UndefinedOr.match(branch.$, {
                onUndefined: () => new SchemaAST.Arrays(node.isMutable, node.elements, node.rest, annotations, node.checks, encoding, node.context, node.encodingChecks),
                onDefined: (item) =>
                    new SchemaAST.Arrays(
                        node.isMutable,
                        node.elements.map((el) => annotateAst(el, item)),
                        node.rest.map((rest) => annotateAst(rest, item)),
                        annotations,
                        node.checks,
                        encoding,
                        node.context,
                        node.encodingChecks,
                    ),
            }),
        ),
        Match.tag(
            'Declaration',
            (node): SchemaAST.AST =>
                new SchemaAST.Declaration(
                    node.typeParameters.map((param) => annotateAst(param, tree)),
                    node.run,
                    annotations,
                    node.checks,
                    encoding,
                    node.context,
                    node.encodingChecks,
                    node.encodingRun,
                ),
        ),
        Match.tag('Boolean', (node): SchemaAST.AST => new SchemaAST.Boolean(annotations, node.checks, encoding, node.context)),
        Match.tag('Number', (node): SchemaAST.AST => new SchemaAST.Number(annotations, node.checks, encoding, node.context)),
        Match.tag('String', (node): SchemaAST.AST => new SchemaAST.String(annotations, node.checks, encoding, node.context)),
        Match.orElse(() => (branch._ === undefined ? ast : Schema.make<Schema.Top>(ast).annotate({ description: branch._ }).ast)),
    );
};
const describeObjects = (node: SchemaAST.Objects, seen = new WeakMap<SchemaAST.AST, SchemaAST.AST>()): SchemaAST.Objects =>
    new SchemaAST.Objects(
        node.propertySignatures.map((property) => new SchemaAST.PropertySignature(property.name, describeSettings(property.type, seen))),
        node.indexSignatures,
        node.annotations,
        node.checks,
        rebuildEncoding(node, (to) => describeSettings(to, seen)),
        node.context,
        node.encodingChecks,
    );
const describeSettings = (ast: SchemaAST.AST, seen = new WeakMap<SchemaAST.AST, SchemaAST.AST>()): SchemaAST.AST =>
    UndefinedOr.match(seen.get(ast), {
        onDefined: identity,
        onUndefined: () => {
            const descend = (node: SchemaAST.AST) => describeSettings(node, seen);
            const encoding = rebuildEncoding(ast, descend);
            const rebuilt =
                ast.annotations?.['identifier'] === 'Settings'
                    ? annotateAst(ast, SETTINGS)
                    : Match.value(ast).pipe(
                          Match.tag('Suspend', (node): SchemaAST.AST => new SchemaAST.Suspend(() => descend(node.thunk()), node.annotations, node.checks, encoding, node.context)),
                          Match.tag('Objects', (node): SchemaAST.AST => describeObjects(node, seen)),
                          Match.tag('Union', (node): SchemaAST.AST => new SchemaAST.Union(node.types.map(descend), node.options, node.annotations, node.checks, encoding, node.context, node.encodingChecks)),
                          Match.tag('Arrays', (node): SchemaAST.AST => new SchemaAST.Arrays(node.isMutable, node.elements.map(descend), node.rest.map(descend), node.annotations, node.checks, encoding, node.context, node.encodingChecks)),
                          Match.tag('Declaration', (node): SchemaAST.AST => new SchemaAST.Declaration(node.typeParameters.map(descend), node.run, node.annotations, node.checks, encoding, node.context, node.encodingChecks, node.encodingRun)),
                          Match.orElse(() => ast),
                      );
            seen.set(ast, rebuilt);
            return rebuilt;
        },
    });

// --- [MODELS] --------------------------------------------------------------------------

// --- [VALUES]

class Enumerated extends Schema.Opaque<Enumerated>()(Schema.Struct({ type: Schema.String, member: Schema.String })) {}
class Located extends Schema.Opaque<Located>()(Schema.Struct({ specifier: Specifier.FromString })) {}
const Nested = Schema.suspend(() => Codec);
const Codec: Schema.Codec<Value, Value<Enumerated | { readonly specifier: string }>> = Schema.Union([Enumerated, Located, Schema.String, Schema.Finite, Schema.Boolean, Schema.Null, Schema.Array(Nested), Schema.Record(Schema.String, Nested)]).annotate({
    description: 'Enumerator or object name, {type, member} enumerator, {specifier} object, points or unit string, nested preference record',
});
const Value = Object.assign(Codec, { Fields: Schema.Record(Schema.String, Codec) });

// --- [OBJECTS]

class Slice extends Schema.Class<Slice, Brand.Brand<'Slice'>>('Slice')({
    offset: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
    limit: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
}) {
    of<A>(items: readonly A[]): readonly A[] {
        return items.slice(this.offset, Option.match(this.limit, { onNone: () => undefined, onSome: (limit) => this.offset + limit }));
    }
}
const slice = Slice.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Written = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));
class Inspect extends Schema.Opaque<Inspect>()(
    Schema.Struct({
        target: Specifier.FromString,
        fields: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromOptionalKey),
        slice,
    }),
) {
    static readonly Result = Schema.Union([Schema.make<typeof Inspection.cases.Object>(describeObjects(Inspection.cases.Object.ast)), Inspection.cases.Items]);
}
class Change extends Schema.Opaque<Change>()(Schema.Struct({ target: Specifier.FromString, values: Value.Fields })) {
    static readonly Result = Written;
    static readonly label = (request: Change): string => `Change ${Record.keys(request.values).join(', ')} of ${request.target.leaf}`;
}
class Call extends Schema.Opaque<Call>()(
    Schema.Struct({
        target: Specifier.FromString,
        collection: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Collection field of target that holds method' })),
        method: Schema.String,
        arguments: Schema.Array(Value).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        properties: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Fields written onto the returned object' })),
    }),
) {
    static readonly Result = Specifier.Reference.mapFields(Struct.assign({ result: Schema.OptionFromOptionalKey(Schema.Json) }));
    static readonly label = (request: Call): string => `Call ${[...Option.toArray(request.collection), request.method].join(' ')} of ${request.target.leaf}`;
}

// --- [SEARCH]

class FindChange extends Schema.Opaque<FindChange>()(
    Schema.Struct({
        mode: FindChangeMode,
        find: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Find preference fields of mode' })),
        change: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Change preference fields of mode' })),
        options: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Find/change option fields of mode' })),
        scope: Schema.OptionFromOptionalKey(Specifier.FromString),
        slice,
    }),
) {
    static readonly Result = Schema.Struct({
        count: Schema.Struct({ matches: Schema.Int, changes: Schema.OptionFromOptionalKey(Schema.Int) }),
        matches: Schema.Array(Schema.Struct({ specifier: Schema.String, text: Schema.OptionFromOptionalKey(Schema.String), page: Schema.OptionFromOptionalKey(Schema.String) })),
    });
}
class Preflight extends Schema.Opaque<Preflight>()(
    Schema.Struct({
        document: Schema.OptionFromOptionalKey(Specifier.FromString),
        profile: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Name in any case' })),
    }),
) {
    static readonly Result = Schema.Array(preflight.PreflightProcess.Run);
}

// --- [TYPESETTING]

class Adjust extends Schema.Opaque<Adjust>()(
    Schema.Struct({
        target: Schema.String.annotate({ description: 'Text or text container specifier, / for text defaults' }),
        deltas: Schema.Struct({
            kerning: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to kerning of the gap after text, negative tightens' })),
            tracking: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to each style run, negative tightens' })),
            baselineShift: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em of point size added to each style run, up positive' })),
            marks: Schema.optionalKey(CharacterStyle.fields.marks.schema.mapFields((fields) => ({ x: fields.x.annotate({ description: MARKS.x }), y: fields.y.annotate({ description: MARKS.y }) }))),
        }).check(Schema.isMinProperties(1)),
    }),
) {
    static readonly Result = Written;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const RequestPayloads = { Adjust, Call, Change, Enumerated, FindChange, Inspect, Located, Preflight } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { RequestPayloads };
