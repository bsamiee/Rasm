import type { ContentOperation, Op } from '@libpdf/core';
import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Cause, Effect, Equal, Match, Number, Optic, Option, Order, Predicate, Record, Result, Schema, SchemaIssue, String, Struct } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import { Raster } from '#/content/raster';
import { Text } from '#/content/text';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Role } from '#/interchange/role';
import { Recognition } from '#/ocr/recognition';
import { Recognizer } from '#/ocr/recognizer';
import { TextLayer } from '#/ocr/text-layer';

// --- [TYPES] ---------------------------------------------------------------------------

type Value = null | number | boolean | string | Name | Dictionary | readonly Value[];

type Node = Element | Content | Referenced;

type Own = Omit<Element, 'kids'>;

type Written = PDFObject | number | boolean | null | readonly Written[] | { readonly [key: string]: Written };

type Tree = {
    readonly structure: PDFObject;
    readonly pages: ReadonlyMap<number, number>;
    readonly annotations: ReadonlyMap<number, number>;
    readonly marks: ReadonlyMap<number, readonly { readonly mcid: number; readonly page: number }[]>;
};

type Parent = { readonly object: PDFObject; readonly page: Option.Option<number>; readonly seen: ReadonlySet<number> };

type Span = { readonly start: number; readonly end: number };

type Walk = { readonly cursor: number; readonly depth: number; readonly sequence: number; readonly path: Option.Option<number>; readonly tagged: boolean; readonly unbalanced: boolean };

type Step = (walk: Walk, operation: ContentOperation, end: number) => readonly [Walk, Option.Option<Span>];

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const MALFORMED = { _tag: 'Malformed' } as const satisfies PdfError['reason'];
const STANDARD = new Set(['http://iso.org/pdf/ssn', 'http://iso.org/pdf2/ssn']);
const TEXTS = { title: 'T', alt: 'Alt', actualText: 'ActualText', expansion: 'E', language: 'Lang', id: 'ID' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Index = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));

class Name extends Schema.Opaque<Name>()(Schema.TaggedStruct('Name', { name: Schema.String })) {}

class Dictionary extends Schema.Opaque<Dictionary>()(
    Schema.TaggedStruct('Dictionary', {
        entries: Schema.Record(
            Schema.String,
            Schema.suspend((): Schema.Codec<Value> => Value),
        ),
    }),
) {}

const Value: Schema.Codec<Value> = Schema.Union([Schema.Null, Schema.Finite, Schema.Boolean, Schema.String, Name, Dictionary, Schema.Array(Schema.suspend((): Schema.Codec<Value> => Value))]);

const Owner = Schema.Literals(['Layout', 'List', 'PrintField', 'Table', 'Artifact', 'XML-1.00', 'HTML-3.20', 'HTML-4.01', 'HTML-5.00', 'OEB-1.00', 'RTF-1.05', 'CSS-1.00', 'CSS-2.00', 'CSS-3.00', 'RDFa-1.10', 'ARIA-1.1', 'NSO', 'UserProperties']);

class Attribute extends Schema.Opaque<Attribute>()(Schema.Struct({ owner: Owner, values: Schema.Record(Schema.String, Value) })) {}

const Reference = Schema.Literals(['MCR', 'OBJR']);

class Element extends Schema.Opaque<Element>()(
    Schema.TaggedStruct('Element', {
        role: Schema.Option(Role),
        name: Schema.String,
        namespace: Schema.Option(Schema.String),
        ...Record.map(TEXTS, () => Schema.Option(Schema.String)),
        attributes: Schema.Array(Attribute),
        kids: Schema.Array(Schema.suspend((): Schema.Codec<Node> => Node)),
    }),
) {}

class Content extends Schema.Opaque<Content>()(Schema.TaggedStruct('Content', { page: Index, mcid: Index, stream: Schema.Option(Index) })) {}

class Referenced extends Schema.Opaque<Referenced>()(Schema.TaggedStruct('Object', { page: Index, object: Index })) {}

const Node = Schema.Union([Element, Content, Referenced]).pipe(Schema.toTaggedUnion('_tag'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const typed = Schema.decodeUnknownOption(Role.Name);

const items = (value: PDFObject): readonly PDFObject[] =>
    value.isArray()
        ? Array.allocate(value.length)
              .keys()
              .map((index) => value.get(index))
              .toArray()
        : [value].filter((single) => !single.isNull());

const entries = (dictionary: PDFObject): readonly (readonly [string, PDFObject])[] => {
    const held: (readonly [string, PDFObject])[] = [];
    dictionary.forEach((item, key) => {
        held.push([`${key}`, item]);
    });
    return held;
};

const text = (value: PDFObject): Option.Option<string> =>
    Option.map(
        Option.liftPredicate(value, (candidate) => candidate.isString()),
        (string) => string.asString(),
    );

const named = (value: PDFObject): Option.Option<string> =>
    Option.map(
        Option.liftPredicate(value, (candidate) => candidate.isName()),
        (name) => name.asName(),
    );

const visited = (object: PDFObject, seen: ReadonlySet<number>): ReadonlySet<number> => (object.isIndirect() ? new Set([...seen, object.asIndirect()]) : seen);

const page = (tree: Tree, reference: PDFObject): Option.Option<number> => Option.fromUndefinedOr(tree.pages.get(reference.asIndirect()));

const value = (object: PDFObject, seen: ReadonlySet<number>): Value =>
    Match.value(object).pipe(
        Match.when(
            (candidate: PDFObject) => candidate.isIndirect() && seen.has(candidate.asIndirect()),
            () => null,
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isBoolean(),
            (flag) => flag.asBoolean(),
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isNumber(),
            (number) => number.asNumber(),
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isName(),
            (name) => Name.make({ name: name.asName() }),
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isString(),
            (string) => string.asString(),
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isArray(),
            (array) => items(array).map((item) => value(item, visited(array, seen))),
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isDictionary(),
            (dictionary) => Dictionary.make({ entries: Record.fromEntries(entries(dictionary).map(([key, item]) => [key, value(item, visited(dictionary, seen))])) }),
        ),
        Match.orElse(() => null),
    );

const written = (document: PDFDocument, item: Value): Written =>
    Match.value(item).pipe(
        Match.when(Predicate.isString, (string): Written => document.newString(string)),
        Match.when(
            (entry: Value): entry is readonly Value[] => Array.isArray(entry),
            (array): Written => array.map((entry) => written(document, entry)),
        ),
        Match.when(
            (entry: Value): entry is Name => Schema.is(Name)(entry),
            ({ name }): Written => document.newName(name),
        ),
        Match.when(
            (entry: Value): entry is Dictionary => Schema.is(Dictionary)(entry),
            ({ entries: held }): Written => Record.map(held, (entry) => written(document, entry)),
        ),
        Match.orElse((scalar): Written => scalar),
    );

const numbers = (node: PDFObject, seen: ReadonlySet<number>): readonly (readonly [number, PDFObject])[] =>
    node.isDictionary()
        ? [
              ...Array.chunksOf(items(node.get('Nums')), 2).flatMap(([key, ...entry]) =>
                  Array.head(entry).pipe(
                      Option.filter(() => key.isInteger()),
                      Option.map((held) => [key.asNumber(), held] as const),
                      Option.toArray,
                  ),
              ),
              ...items(node.get('Kids'))
                  .filter((kid) => !seen.has(kid.asIndirect()))
                  .flatMap((kid) => numbers(kid, visited(kid, seen))),
          ]
        : [];

const role = (structure: PDFObject, visit: { readonly name: string; readonly namespace: Option.Option<PDFObject> }, seen: readonly { readonly name: string; readonly namespace: number }[]): Option.Option<Role> => {
    const key = { name: visit.name, namespace: visit.namespace.pipe(Option.match({ onNone: () => 0, onSome: (namespace) => namespace.asIndirect() })) };
    const standard = visit.namespace.pipe(Option.match({ onNone: () => true, onSome: (namespace) => text(namespace.get('NS')).pipe(Option.exists((uri) => STANDARD.has(uri))) }));
    return Array.contains(seen, key)
        ? Option.none()
        : typed(visit.name).pipe(
              Option.filter(() => standard),
              Option.orElse(() =>
                  Match.value(visit.namespace.pipe(Option.match({ onNone: () => structure.get('RoleMap', visit.name), onSome: (namespace) => namespace.get('RoleMapNS', visit.name) }))).pipe(
                      Match.when(
                          (candidate: PDFObject) => candidate.isName(),
                          (name) => role(structure, { name: name.asName(), namespace: Option.none() }, [...seen, key]),
                      ),
                      Match.when(
                          (candidate: PDFObject) => candidate.isArray() && candidate.get(0).isName(),
                          (pair) => role(structure, { name: pair.get(0).asName(), namespace: Option.liftPredicate(pair.get(1), (namespace) => namespace.isDictionary()) }, [...seen, key]),
                      ),
                      Match.orElse(() => Option.none()),
                  ),
              ),
          );
};

const references = {
    MCR: (tree, parent, reference) => {
        const number = reference.isInteger() ? reference : reference.get('MCID');
        const mcid = number.asNumber();
        return page(tree, reference.get('Pg')).pipe(
            Option.orElse(() => parent.page),
            Option.orElse(() =>
                Option.fromUndefinedOr(tree.marks.get(parent.object.asIndirect())).pipe(
                    Option.flatMap(Array.findFirst((mark) => mark.mcid === mcid)),
                    Option.map((mark) => mark.page),
                ),
            ),
            Option.filter(() => number.isInteger() && mcid >= 0),
            Option.map((at) => Option.some<Node>(Content.make({ page: at, mcid, stream: Option.liftPredicate(reference.get('Stm'), (stream) => stream.isIndirect()).pipe(Option.map((stream) => stream.asIndirect())) }))),
            Result.fromOption(() => PdfError.of(MALFORMED, `structure marked content ${mcid}`)()),
        );
    },
    OBJR: (tree, parent, reference) => {
        const object = reference.get('Obj').asIndirect();
        return page(tree, reference.get('Pg')).pipe(
            Option.orElse(() => Option.fromUndefinedOr(tree.annotations.get(object))),
            Option.orElse(() => parent.page),
            Option.filter(() => object > 0),
            Option.map((at) => Option.some<Node>(Referenced.make({ page: at, object }))),
            Result.fromOption(() => PdfError.of(MALFORMED, `structure object ${object}`)()),
        );
    },
} as const satisfies Record<typeof Reference.Type, (tree: Tree, parent: Parent, reference: PDFObject) => Result.Result<Option.Option<Node>, PdfError>>;

const element = (tree: Tree, parent: Parent, object: PDFObject): Result.Result<Element, PdfError> => {
    const name = object.get('S').asName();
    const scope = { object, page: page(tree, object.get('Pg')), seen: visited(object, parent.seen) };
    return Result.all({
        kids: Result.all(
            items(object.get('K')).map((node) =>
                Match.value({ integer: node.isInteger(), reference: named(node.get('Type')).pipe(Option.flatMap(Schema.decodeUnknownOption(Reference)), Option.getOrUndefined), element: node.get('S').isName() && !scope.seen.has(node.asIndirect()) }).pipe(
                    Match.when({ integer: true }, () => references.MCR(tree, scope, node)),
                    Match.when({ reference: Match.defined }, ({ reference }) => references[reference](tree, scope, node)),
                    Match.when({ element: true }, () => Result.map(element(tree, scope, node), Option.some<Node>)),
                    Match.orElse(() => Result.succeedNone),
                ),
            ),
        ),
        found: Result.all(
            [...items(object.get('C')).flatMap((held) => named(held).pipe(Option.match({ onNone: () => [], onSome: (key) => items(tree.structure.get('ClassMap', key)) }))), ...items(object.get('A'))]
                .filter((candidate) => candidate.isDictionary())
                .map((dictionary) => {
                    const owner = named(dictionary.get('O'));
                    return owner.pipe(
                        Option.flatMap(Schema.decodeUnknownOption(Owner)),
                        Option.map((decoded) => Attribute.make({ owner: decoded, values: Record.remove(Record.fromEntries(entries(dictionary).map(([key, item]) => [key, value(item, visited(dictionary, new Set()))])), 'O') })),
                        Result.fromOption(() => PdfError.of(MALFORMED, owner.pipe(Option.match({ onNone: () => 'structure attribute owner', onSome: (held) => `structure attribute owner ${held}` })))()),
                    );
                }),
        ),
    }).pipe(
        Result.map(({ kids, found }) =>
            Element.make({
                role: role(tree.structure, { name, namespace: Option.liftPredicate(object.get('NS'), (namespace) => namespace.isDictionary()) }, []),
                name,
                namespace: text(object.get('NS', 'NS')),
                ...Record.map(TEXTS, (key) => text(object.get(key))),
                attributes: [
                    ...Record.values(
                        Record.map(
                            Array.groupBy(
                                found.filter((held) => held.owner !== 'NSO'),
                                (held): string => held.owner,
                            ),
                            (group) => Attribute.make({ owner: Array.headNonEmpty(group).owner, values: Record.fromEntries(group.flatMap((held) => Record.toEntries(held.values))) }),
                        ),
                    ),
                    ...found.filter((held) => held.owner === 'NSO'),
                ],
                kids: Array.getSomes(kids),
            }),
        ),
    );
};

const place = (
    document: PDFDocument,
    scope: { readonly parent: PDFObject; readonly namespaces: ReadonlyMap<string, PDFObject> },
    node: Element,
): {
    readonly object: PDFObject;
    readonly marks: readonly { readonly holder: number; readonly page: number; readonly mcid: number; readonly element: PDFObject }[];
    readonly owned: readonly { readonly object: number; readonly element: PDFObject }[];
    readonly ids: readonly (readonly [string, PDFObject])[];
} => {
    const first = Option.map(
        Array.findFirst(node.kids.filter(Node.guards.Content), ({ stream }) => Option.isNone(stream)),
        (content) => content.page,
    );
    const object = document.addObject({
        Type: 'StructElem',
        S: document.newName(node.name),
        P: scope.parent,
        ...Record.getSomes<string, Written>({
            NS: Option.flatMapNullishOr(node.namespace, (uri) => scope.namespaces.get(uri)),
            Pg: Option.map(first, (at) => document.findPage(at)),
            A: Option.map(Option.liftPredicate(node.attributes, Array.isReadonlyArrayNonEmpty), (held) => held.map(({ owner, values }) => ({ O: document.newName(owner), ...Record.map(values, (entry) => written(document, entry)) }))),
            ...Record.map(
                Struct.renameKeys(Struct.pick(node, Struct.keys(TEXTS)), TEXTS),
                Option.map((string: string) => document.newString(string)),
            ),
        }),
    });
    const kids = node.kids.map((kid) =>
        Node.match(kid, {
            Element: (child) => {
                const placed = place(document, { ...scope, parent: object }, child);
                return { ...placed, reference: placed.object };
            },
            Content: ({ page: at, mcid, stream }) => ({
                reference: Option.isNone(stream) && Equal.equals(first, Option.some(at)) ? mcid : { Type: 'MCR', Pg: document.findPage(at), MCID: mcid, ...Record.getSomes({ Stm: Option.map(stream, (number) => document.newIndirect(number)) }) },
                marks: [{ holder: Option.getOrElse(stream, () => document.findPage(at).asIndirect()), page: at, mcid, element: object }],
                owned: [],
                ids: [],
            }),
            Object: ({ page: at, object: number }) => ({ reference: { Type: 'OBJR', Pg: document.findPage(at), Obj: document.newIndirect(number) }, marks: [], owned: [{ object: number, element: object }], ids: [] }),
        }),
    );
    object.put(
        'K',
        kids.map(({ reference }) => reference),
    );
    return {
        object,
        marks: kids.flatMap(({ marks }) => marks),
        owned: kids.flatMap((kid) => kid.owned),
        ids: [
            ...node.id.pipe(
                Option.map((id) => [id, object] as const),
                Option.toArray,
            ),
            ...kids.flatMap(({ ids }) => ids),
        ],
    };
};

const flatten = (forest: readonly Node[]): readonly Element[] => forest.filter(Node.guards.Element).flatMap((node) => [node, ...flatten(node.kids)]);

const rebuilt = (pending: readonly Own[], node: Element): readonly [readonly Own[], Element] => {
    const [left, kids] = Array.mapAccum(node.kids, pending.slice(1), (rest, kid): readonly [readonly Own[], Node] => (Node.guards.Element(kid) ? rebuilt(rest, kid) : [rest, kid]));
    return [left, Element.make({ ...Option.getOrElse(Array.head(pending), () => Struct.omit(node, ['kids'])), kids })];
};

const read = Effect.fn('Structure.read')(function* (document: PDFDocument) {
    const found = yield* Effect.try({
        try: () =>
            Option.match(
                Option.liftPredicate(document.getTrailer().get('Root', 'StructTreeRoot'), (structure) => structure.isDictionary()),
                {
                    onNone: (): Result.Result<readonly Element[], PdfError> => Result.succeed([]),
                    onSome: (structure) => {
                        const indices = Document.indices(document);
                        const parents = new Map(numbers(structure.get('ParentTree'), new Set()));
                        const tree: Tree = {
                            structure,
                            pages: new Map(indices.map((index) => [document.findPage(index).asIndirect(), index])),
                            annotations: new Map(indices.flatMap((index) => items(document.findPage(index).get('Annots')).map((annotation) => [annotation.asIndirect(), index] as const))),
                            marks: Map.groupBy(
                                indices.flatMap((at) => {
                                    const key = document.findPage(at).get('StructParents');
                                    return Option.fromUndefinedOr(key.isInteger() ? parents.get(key.asNumber()) : undefined)
                                        .pipe(
                                            Option.map(items),
                                            Option.getOrElse((): readonly PDFObject[] => []),
                                        )
                                        .map((parent, mcid) => ({ element: parent.asIndirect(), mcid, page: at }));
                                }),
                                (mark) => mark.element,
                            ),
                        };
                        return Result.all(
                            items(structure.get('K'))
                                .filter((node) => node.get('S').isName())
                                .map((node) => element(tree, { object: structure, page: Option.none(), seen: new Set() }, node)),
                        );
                    },
                },
            ),
        catch: PdfError.of(ENGINE, 'structure tree'),
    });
    return Option.liftPredicate(yield* Effect.fromResult(found), Array.isReadonlyArrayNonEmpty);
});

const write = Effect.fn('Structure.write')(function* (document: PDFDocument, roots: Array.NonEmptyReadonlyArray<Element>) {
    const elements = flatten(roots);
    const count = yield* Effect.try({ try: () => document.countPages(), catch: PdfError.of(ENGINE, 'structure tree') });
    yield* Array.findFirst(
        elements.flatMap(({ kids }) => kids.filter(Node.isAnyOf(['Content', 'Object']))),
        (node) => node.page >= count,
    ).pipe(
        Option.map((node) => new Cause.NoSuchElementError(`page index ${node.page} outside a document of ${count} pages`)),
        Effect.transposeOption,
    );
    yield* Array.findFirst(elements, ({ name, role: resolved }) => Option.exists(typed(name), (standard) => Option.isSome(resolved) && !Equal.equals(Option.some(standard), resolved))).pipe(
        Option.map(({ name }) => PdfError.of(MALFORMED, `structure role ${name}`)()),
        Effect.transposeOption,
    );
    const mappings = Array.dedupe(
        elements.flatMap(({ name, namespace, role: resolved }) =>
            resolved.pipe(
                Option.filter(() => Option.isNone(typed(name))),
                Option.flatMap(Schema.encodeOption(Role.Name)),
                Option.map((target) => ({ name, namespace, target })),
                Option.toArray,
            ),
        ),
    );
    yield* Array.findFirst(mappings, (entry, index) => mappings.some((other, at) => at !== index && other.name === entry.name && Equal.equals(other.namespace, entry.namespace))).pipe(
        Option.map((entry) => PdfError.of(MALFORMED, `structure role ${entry.name}`)()),
        Effect.transposeOption,
    );
    const { structure, placed } = yield* Effect.try({
        try: () => {
            const namespaces = new Map(
                Array.dedupe(Array.getSomes(elements.map((node) => node.namespace))).map(
                    (uri) =>
                        [
                            uri,
                            document.addObject({
                                Type: 'Namespace',
                                NS: document.newString(uri),
                                ...Record.getSomes<string, Written>({
                                    RoleMapNS: Option.map(
                                        Option.liftPredicate(
                                            mappings.filter((entry) => Equal.equals(entry.namespace, Option.some(uri))),
                                            Array.isReadonlyArrayNonEmpty,
                                        ),
                                        (held) => Record.fromEntries(held.map((entry) => [entry.name, document.newName(entry.target)])),
                                    ),
                                }),
                            }),
                        ] as const,
                ),
            );
            const created = document.createObject();
            return { structure: created, placed: roots.map((root) => place(document, { parent: created, namespaces }, root)) };
        },
        catch: PdfError.of(ENGINE, 'structure tree'),
    });
    const owned = placed.flatMap((entry) => entry.owned);
    const ids = placed.flatMap((entry) => entry.ids);
    const holders = Map.groupBy(
        placed.flatMap((entry) => entry.marks),
        (mark) => mark.holder,
    );
    yield* Effect.transposeOption(
        Option.fromUndefinedOr(
            holders
                .values()
                .flatMap((group) => Map.groupBy(group, (mark) => mark.mcid).values())
                .find((same) => same.length > 1),
        ).pipe(
            Option.flatMap(Array.head),
            Option.map((mark) => PdfError.of(MALFORMED, `structure marked content ${mark.mcid} on page ${mark.page + 1}`)()),
        ),
    );
    yield* Effect.transposeOption(
        Option.fromUndefinedOr(
            Map.groupBy(ids, ([id]) => id)
                .entries()
                .find(([, group]) => group.length > 1),
        ).pipe(Option.map(([id]) => PdfError.of(MALFORMED, `structure element id ${id}`)())),
    );
    yield* Effect.try({
        try: () => {
            const catalog = document.getTrailer().get('Root');
            const containers = holders.entries().toArray();
            const keyed = new Set(owned.map((entry) => entry.object));
            containers.forEach(([holder], key) => {
                document.newIndirect(holder).put('StructParents', key);
            });
            owned.forEach((entry, index) => {
                document.newIndirect(entry.object).put('StructParent', containers.length + index);
            });
            Document.indices(document).forEach((index) => {
                const leaf = document.findPage(index);
                if (!holders.has(leaf.asIndirect())) {
                    leaf.delete('StructParents');
                }
                items(leaf.get('Annots'))
                    .filter((annotation) => !keyed.has(annotation.asIndirect()))
                    .forEach((annotation) => {
                        annotation.delete('StructParent');
                    });
                leaf.put('Tabs', 'S');
            });
            structure.writeObject({
                Type: 'StructTreeRoot',
                K: placed.map((entry) => entry.object),
                ParentTree: document.addObject({
                    Nums: [
                        ...containers.flatMap(([, group], key) => {
                            const byMcid = new Map(group.map((mark) => [mark.mcid, mark.element]));
                            return [
                                key,
                                Array.allocate(group.reduce((length, mark) => Number.max(length, mark.mcid + 1), 0))
                                    .keys()
                                    .map((mcid) => byMcid.get(mcid) ?? null)
                                    .toArray(),
                            ];
                        }),
                        ...owned.flatMap((entry, index) => [containers.length + index, entry.element]),
                    ],
                }),
                ParentTreeNextKey: containers.length + owned.length,
                ...Record.getSomes<string, Written>({
                    RoleMap: Option.map(
                        Option.liftPredicate(
                            mappings.filter((entry) => Option.isNone(entry.namespace)),
                            Array.isReadonlyArrayNonEmpty,
                        ),
                        (held) => Record.fromEntries(held.map((entry) => [entry.name, document.newName(entry.target)])),
                    ),
                    IDTree: Option.map(
                        Option.liftPredicate(
                            Array.sort(
                                ids,
                                Order.mapInput(Order.String, ([id]: readonly [string, PDFObject]) => id),
                            ),
                            Array.isReadonlyArrayNonEmpty,
                        ),
                        (held) => document.addObject({ Names: held.flatMap(([id, target]) => [document.newString(id), target]) }),
                    ),
                }),
            });
            catalog.put('StructTreeRoot', structure);
            Option.match(
                Option.liftPredicate(catalog.get('MarkInfo'), (info) => info.isDictionary()),
                {
                    onNone: () => {
                        catalog.put('MarkInfo', { Marked: true });
                    },
                    onSome: (info) => {
                        info.put('Marked', true);
                    },
                },
            );
        },
        catch: PdfError.of(ENGINE, 'structure tree'),
    });
});

const libpdf = Effect.tryPromise({ try: () => import('@libpdf/core'), catch: PdfError.of({ _tag: 'Unavailable' }, '@libpdf/core') });

const opened: Step = (walk, operation) => [{ ...walk, depth: walk.depth + 1, sequence: walk.depth === 0 ? walk.cursor : walk.sequence, tagged: walk.tagged || ('operands' in operation && operation.operands.some((token) => Predicate.hasProperty(token, 'entries') && token.entries.has('MCID'))) }, Option.none()];

const begun: Step = (walk) => [{ ...walk, path: Option.orElse(walk.path, () => Option.some(walk.cursor).pipe(Option.filter(() => walk.depth === 0))) }, Option.none()];

const painted: Step = (walk, _, end) => [{ ...walk, path: Option.none() }, Option.map(walk.path, (start) => ({ start, end }))];

const drawn: Step = (walk, _, end) => [walk, Option.some({ start: walk.cursor, end }).pipe(Option.filter(() => walk.depth === 0))];

const STEPS = new Map<string, Step>(
    Record.toEntries({
        BMC: opened,
        BDC: opened,
        EMC: (walk, _, end) => [{ ...walk, depth: walk.depth - 1, unbalanced: walk.unbalanced || walk.depth === 0 }, Option.some({ start: walk.sequence, end }).pipe(Option.filter(() => walk.depth === 1))],
        m: begun,
        re: begun,
        S: painted,
        s: painted,
        f: painted,
        F: painted,
        'f*': painted,
        B: painted,
        'B*': painted,
        b: painted,
        'b*': painted,
        n: painted,
        Tj: drawn,
        TJ: drawn,
        "'": drawn,
        '"': drawn,
        Do: drawn,
        sh: drawn,
        BI: drawn,
    } satisfies Partial<Record<Op, Step>>),
);

const standard = (type: (typeof Role.cases.Standard.Type)['type']): Role => Role.cases.Standard.make({ type });

const create = (kind: Role, kids: readonly Node[], { alt = Option.none(), attributes = [] }: Partial<Pick<Element, 'alt' | 'attributes'>> = {}): Element =>
    Element.make({ ...Record.map(TEXTS, () => Option.none<string>()), namespace: Option.none(), role: Option.some(kind), name: Schema.encodeSync(Role.Name)(kind), alt, attributes, kids });

const envelope = (lines: readonly (typeof Recognition.Line.Type)[]): Option.Option<Box> => Box.unionAll(lines.flatMap(({ words }) => words.map(({ quad }) => quad.bounds())));

const leaves = Recognition.Block.matchOrElse({ List: (list): readonly Option.Option<Box>[] => list.items.map(envelope), Table: ({ cells }) => cells.map(({ bounds }) => Option.some(bounds)) }, ({ lines }) => [envelope(lines)]);

const mark = Effect.fnUntraced(function* (document: PDFDocument, { index, bytes }: { readonly index: number; readonly bytes: Uint8Array }, marks: readonly { readonly span: Span; readonly open: Uint8Array }[]) {
    const subject = `page ${index + 1} marked content`;
    const mupdf = yield* Document.mupdf;
    const close = (yield* libpdf).ops.endMarkedContent().toBytes();
    const buffer = yield* Document.acquire(() => new mupdf.Buffer(), subject);
    yield* Effect.try({
        try: () => {
            buffer.writeBuffer(
                bytes.subarray(
                    marks.reduce((cursor, { span: { start, end }, open }) => {
                        [bytes.subarray(cursor, start), open, bytes.subarray(start, end), close].forEach((part) => {
                            buffer.writeLine('');
                            buffer.writeBuffer(part);
                        });
                        return end;
                    }, 0),
                ),
            );
            document.findPage(index).put('Contents', document.addStream(buffer, {}));
        },
        catch: PdfError.of(ENGINE, subject),
    });
}, Effect.scoped);

const autotag = Effect.fn('Structure.autotag')(function* (document: PDFDocument, { resolution, languages }: { readonly resolution: number; readonly languages: readonly Intl.Locale[] }) {
    const mupdf = yield* Document.mupdf;
    const { ContentStreamParser, PdfDict, PdfNumber, ops } = yield* libpdf;
    const recognizer = yield* Recognizer;
    const roots = yield* read(document);
    const opener = (tag: string, mcid: number): Uint8Array => ops.beginMarkedContentProps(tag, PdfDict.of({ MCID: PdfNumber.of(mcid) })).toBytes();
    const parse = Effect.fnUntraced(function* (index: number) {
        const subject = `page ${index + 1} marked content`;
        const buffer = yield* Document.acquire(() => new mupdf.Buffer(), subject);
        const { bytes, operations } = yield* Effect.try({
            try: () => {
                items(document.findPage(index).get('Contents')).forEach((stream) => {
                    buffer.writeLine('');
                    buffer.writeBuffer(stream.readStream());
                });
                const source = buffer.asUint8Array().slice();
                const parser = new ContentStreamParser(source);
                return {
                    bytes: source,
                    operations: Iterator.from(parser)
                        .map((operation) => ({ operation, end: parser.tokenizer.position }))
                        .toArray(),
                };
            },
            catch: PdfError.of(MALFORMED, subject),
        });
        const [walked, found] = Array.mapAccum(operations, { cursor: 0, depth: 0, sequence: 0, path: Option.none<number>(), tagged: false, unbalanced: false }, (walk: Walk, { operation, end }): readonly [Walk, Option.Option<Span>] => {
            const [next, span] = Option.fromUndefinedOr(STEPS.get(operation.operator)).pipe(Option.match({ onNone: () => [walk, Option.none<Span>()] as const, onSome: (step) => step(walk, operation, end) }));
            return [{ ...next, cursor: end }, span];
        });
        yield* Effect.when(PdfError.of(MALFORMED, subject)(), Effect.succeed(walked.unbalanced || walked.depth !== 0));
        return { index, bytes, spans: walked.tagged ? [] : Array.getSomes(found) };
    }, Effect.scoped);
    const geometric = (index: number) => Text.extract({ document, index }, { order: 'Geometric' });
    const targets = yield* Effect.forEach(
        (yield* Effect.forEach(Document.indices(document), parse)).filter(({ spans }) => Array.isArrayNonEmpty(spans)),
        Effect.fnUntraced(function* ({ index, ...parsed }) {
            const pixmap = yield* Raster.render({ document, index }, { resolution, colorSpace: 'RGB' });
            const recognition = yield* Effect.flatMap(Raster.bitmap(pixmap), (bitmap) => recognizer.recognize(bitmap, { languages }));
            const layout = yield* geometric(index);
            const { words } = String.isNonEmpty(layout.text().trim()) ? { words: 0 } : yield* TextLayer.write(document, index, { recognition, resolution });
            const [{ bytes, spans }, { blocks }] = words > 0 ? yield* Effect.all([parse(index), geometric(index)]) : [parsed, layout];
            const scale = Length.to({ _tag: 'Absolute', value: 1 / resolution, unit: 'in' }, 'pt');
            const { x, y } = Document.boundaries(yield* Document.page(document, index)).CropBox;
            const placed = Transform.make({ a: scale, b: 0, c: 0, d: scale, e: x, f: y });
            return { index, bytes, spans, blocks, recognition, regions: recognition.blocks.flatMap((block) => leaves(block).map((box) => ({ block, box: Option.map(box, (bounds) => placed.applyBox(bounds)) }))) };
        }, Effect.scoped),
    );
    const units = targets.flatMap(({ index, spans }) => spans.map((_, local) => ({ index, local })));
    const measured = yield* Array.match(units, {
        onEmpty: () => Effect.succeed(new Map<number, Box>()),
        onNonEmpty: Effect.fnUntraced(function* (all) {
            const copy = yield* Document.open(yield* Document.save(document));
            yield* Effect.forEach(targets, (target) =>
                mark(
                    copy,
                    target,
                    target.spans.map((span, local) => ({ span, open: opener('Span', local) })),
                ),
            );
            yield* write(
                copy,
                Array.map(all, ({ index, local }) => create(standard('Span'), [Content.make({ page: index, mcid: local, stream: Option.none() })])),
            );
            const layouts = yield* Effect.forEach(targets, ({ index }) => Text.extract({ document: copy, index }, { order: 'Structure' }));
            return new Map(
                layouts.flatMap(({ blocks }) =>
                    blocks.filter(Text.Layout.Block.guards.Text).flatMap(({ structure }) =>
                        Array.head(structure).pipe(
                            Option.map(({ index, bounds }) => [index, bounds] as const),
                            Option.toArray,
                        ),
                    ),
                ),
            );
        }),
    });
    const centers = Map.groupBy(
        units.flatMap((unit, global) =>
            Option.fromUndefinedOr(measured.get(global)).pipe(
                Option.map((bounds) => ({ ...unit, center: bounds.center })),
                Option.toArray,
            ),
        ),
        ({ index }) => index,
    );
    const recognized = targets
        .flatMap((target) =>
            Option.fromUndefinedOr(centers.get(target.index)).pipe(
                Option.map((texts) => ({ target, texts })),
                Option.toArray,
            ),
        )
        .map(({ target, texts }) => {
            const content = texts
                .map((unit) => ({
                    ...unit,
                    rank: Array.findFirstIndex(target.blocks, ({ bounds }) => bounds.containsPoint(unit.center)).pipe(Option.getOrElse(() => target.blocks.length)),
                    region: Array.findFirst(target.regions, ({ box }) => Option.exists(box, (bounds) => bounds.containsPoint(unit.center))),
                }))
                .filter(({ region }) => !Option.exists(region, ({ block }) => Recognition.Block.guards.Artifact(block)))
                .map((unit, mcid) => ({ ...unit, mcid }));
            const [held, loose] = Array.partition(content, (unit) => unit.region.pipe(Option.match({ onNone: () => Result.fail(unit), onSome: (region) => Result.succeed({ ...unit, region }) })));
            const owners = Map.groupBy(held, ({ region }) => region);
            const groups = Array.sortWith(
                [
                    ...target.recognition.blocks.flatMap((block) => {
                        const owned = target.regions.filter((region) => region.block === block).map((region) => owners.get(region) ?? []);
                        return Array.match(owned.flat(), {
                            onEmpty: () => [],
                            onNonEmpty: (all) => [
                                {
                                    rank: Array.min(
                                        Array.map(all, ({ rank }) => rank),
                                        Order.Number,
                                    ),
                                    block,
                                    owned,
                                },
                            ],
                        });
                    }),
                    ...Map.groupBy(loose, ({ rank }) => rank)
                        .entries()
                        .map(([rank, line]) => ({ rank, block: Recognition.Block.cases.Paragraph.make({ lines: [] }), owned: [line] })),
                ],
                ({ rank }) => rank,
                Order.Number,
            );
            return { target, content, groups };
        });
    const [, built] = Array.mapAccum(
        recognized.flatMap(({ target, groups }) => groups.map((group) => ({ ...group, index: target.index }))),
        roots.pipe(
            Option.flatMap((held) => Array.last(flatten(held).flatMap(({ role: resolved }) => resolved.pipe(Option.filter(Role.guards.Heading), Option.toArray)))),
            Option.match({ onNone: () => 0, onSome: ({ level }) => level }),
        ),
        (before, { index, block, owned }) => {
            const level = Recognition.Block.guards.Heading(block) ? Math.min(block.level, before + 1) : before;
            const contents = owned.map((held) => held.map(({ mcid }) => Content.make({ page: index, mcid, stream: Option.none() })));
            return [
                level,
                {
                    index,
                    element: Recognition.Block.matchOrElse(
                        block,
                        {
                            Heading: () => create(Role.cases.Heading.make({ level }), contents.flat()),
                            List: () =>
                                create(
                                    standard('L'),
                                    contents.map((item) => create(standard('LI'), [create(standard('LBody'), item)])),
                                ),
                            Table: ({ cells }) =>
                                create(
                                    standard('Table'),
                                    Map.groupBy(
                                        Array.sort(
                                            Array.zipWith(cells, contents, (cell, kids) => ({ ...cell, kids })),
                                            Order.Struct({ row: Order.Number, column: Order.Number }),
                                        ),
                                        ({ row }) => row,
                                    )
                                        .values()
                                        .map((row) =>
                                            create(
                                                standard('TR'),
                                                row.map(({ header, rowSpan, columnSpan, kids }) =>
                                                    create(standard(header ? 'TH' : 'TD'), kids, {
                                                        attributes: [
                                                            Attribute.make({
                                                                owner: 'Table',
                                                                values: Record.getSomes<string, Value>({ Scope: Option.some(Name.make({ name: 'Column' })).pipe(Option.filter(() => header)), RowSpan: Option.liftPredicate(rowSpan, (span) => span > 1), ColSpan: Option.liftPredicate(columnSpan, (span) => span > 1) }),
                                                            }),
                                                        ].filter(({ values }) => !Record.isEmptyRecord(values)),
                                                    }),
                                                ),
                                            ),
                                        )
                                        .toArray(),
                                ),
                            Formula: ({ latex }) => create(standard('Formula'), contents.flat(), { alt: latex }),
                        },
                        () => create(standard('P'), contents.flat()),
                    ),
                },
            ] as const;
        },
    );
    const elements = Map.groupBy(built, ({ index }) => index);
    yield* Effect.forEach(
        recognized,
        ({ target, content }) => {
            const openers = new Map(
                flatten((elements.get(target.index) ?? []).map(Struct.get('element'))).flatMap(({ name, kids }) =>
                    kids.filter(Node.guards.Content).flatMap(({ mcid }) =>
                        Array.get(content, mcid).pipe(
                            Option.map(({ local }) => [local, opener(name, mcid)] as const),
                            Option.toArray,
                        ),
                    ),
                ),
            );
            return mark(
                document,
                target,
                target.spans.map((span, local) => ({ span, open: openers.get(local) ?? ops.beginMarkedContent('Artifact').toBytes() })),
            );
        },
        { discard: true },
    );
    yield* Option.liftPredicate(built.map(Struct.get('element')), Array.isArrayNonEmpty).pipe(
        Option.map((ours) =>
            write(
                document,
                Option.match(roots, {
                    onNone: () => Array.of(create(standard('Document'), ours)),
                    onSome: (held) =>
                        Array.findFirstIndex(held, ({ role: resolved }) => Option.exists(resolved, Equal.equals(standard('Document')))).pipe(
                            Option.match({ onNone: () => Array.appendAll(held, ours), onSome: (at) => Array.map(held, (root, index) => (index === at ? Element.make({ ...root, kids: [...root.kids, ...ours] }) : root)) }),
                        ),
                }),
            ),
        ),
        Effect.transposeOption,
    );
    return { pages: recognized.map(({ target }) => target.index) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Structure = {
    Element,
    Node,
    Attribute,
    Owner,
    Value,
    Name,
    Dictionary,
    read,
    write,
    autotag,
    elements: Optic.makeOptional<Array.NonEmptyReadonlyArray<Element>, readonly Own[]>(
        (roots) => Result.succeed(flatten(roots).map((node) => Struct.omit(node, ['kids']))),
        (replaced, roots) => (replaced.length === flatten(roots).length ? Result.succeed(Array.mapAccum(roots, replaced, rebuilt)[1]) : Result.fail(new SchemaIssue.InvalidValue({ message: `${replaced.length} elements replace ${flatten(roots).length}` }, replaced))),
    ) satisfies Optic.Traversal<Array.NonEmptyReadonlyArray<Element>, Own>,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Structure };
