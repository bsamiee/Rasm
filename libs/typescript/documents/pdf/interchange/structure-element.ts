import { Array, Effect, Equal, HashSet, Match, Number, Optic, Option, Order, Predicate, Record, Result, Schema, SchemaIssue, Struct } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import type { PdfDocument } from '#/document';
import { PdfObject } from '#/engines/object';
import { PdfError } from '#/errors';
import { Role } from '#/interchange/role';

// --- [VALUES] --------------------------------------------------------------------------

const STANDARD = new Set(['http://iso.org/pdf/ssn', 'http://iso.org/pdf2/ssn']);
const TEXTS = { title: 'T', alt: 'Alt', actualText: 'ActualText', expansion: 'E', language: 'Lang', id: 'ID' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Written = PDFObject | number | boolean | null | readonly Written[] | { readonly [key: string]: Written };

type Tree = { readonly structure: PDFObject; readonly pages: ReadonlyMap<number, number>; readonly annotations: ReadonlyMap<number, number>; readonly marks: ReadonlyMap<number, readonly { readonly mcid: number; readonly page: number }[]> };

type Parent = { readonly object: PDFObject; readonly page: Option.Option<number>; readonly seen: HashSet.HashSet<number> };

const Name = Schema.TaggedStruct('Name', { name: Schema.String });

type StructureValue = null | number | boolean | string | typeof Name.Type | { readonly _tag: 'Dictionary'; readonly entries: Readonly<Record<string, StructureValue>> } | readonly StructureValue[];

const Dictionary = Schema.TaggedStruct('Dictionary', {
    entries: Schema.Record(
        Schema.String,
        Schema.suspend((): Schema.Codec<StructureValue> => Value),
    ),
});

const Value: Schema.Codec<StructureValue> = Schema.Union([Schema.Null, Schema.Finite, Schema.Boolean, Schema.String, Name, Dictionary, Schema.Array(Schema.suspend((): Schema.Codec<StructureValue> => Value))]);

const Owner = Schema.Literals(['Layout', 'List', 'PrintField', 'Table', 'Artifact', 'XML-1.00', 'HTML-3.20', 'HTML-4.01', 'HTML-5.00', 'OEB-1.00', 'RTF-1.05', 'CSS-1.00', 'CSS-2.00', 'CSS-3.00', 'RDFa-1.10', 'ARIA-1.1', 'NSO', 'UserProperties']);

const Attribute = Schema.Struct({ owner: Owner, values: Schema.Record(Schema.String, Value) });

const Reference = Schema.Literals(['MCR', 'OBJR']);

const Content = Schema.TaggedStruct('Content', { page: Schema.Natural, mcid: Schema.Natural, stream: Schema.Option(Schema.Natural) });

const Referenced = Schema.TaggedStruct('Object', { page: Schema.Natural, object: Schema.Natural });

type StructureNode = StructureElement | typeof Content.Type | typeof Referenced.Type;

class StructureElement extends Schema.Opaque<StructureElement>()(
    Schema.TaggedStruct('Element', { role: Schema.Option(Role), name: Schema.String, namespace: Schema.Option(Schema.String), ...Record.map(TEXTS, () => Schema.Option(Schema.String)), attributes: Schema.Array(Attribute), kids: Schema.Array(Schema.suspend((): Schema.Codec<StructureNode> => Node)) }),
) {
    static readonly Attribute = Attribute;
    static readonly Name = Name;
    static readonly Dictionary = Dictionary;
    static readonly Content = Content;
    static readonly Referenced = Referenced;

    static readonly of = (role: Role, kids: readonly StructureNode[], rest: Partial<Omit<StructureElement, '_tag' | 'role' | 'kids'>> = {}): StructureElement =>
        StructureElement.make({ role: Option.some(role), name: role, namespace: Option.none(), ...Struct.Record(Struct.keys(TEXTS), Option.none<string>()), attributes: [], ...rest, kids });

    static readonly elementsOf = (forest: readonly StructureNode[]): readonly StructureElement[] => forest.filter(Node.guards.Element).flatMap((node) => [node, ...StructureElement.elementsOf(node.kids)]);

    static readonly relocate = (roots: readonly StructureElement[], place: { readonly page: (index: number) => Option.Option<number>; readonly object: (number: number) => number }): readonly StructureElement[] => roots.flatMap((root) => relocateNode(root, place)).filter(Node.guards.Element);

    static readonly elements = Optic.makeOptional<Array.NonEmptyReadonlyArray<StructureElement>, readonly Omit<StructureElement, 'kids'>[]>(
        (roots) => Result.succeed(StructureElement.elementsOf(roots).map(Struct.omit(['kids']))),
        (replaced, roots) => {
            const { length } = StructureElement.elementsOf(roots);
            return replaced.length === length ? Result.succeed(Array.mapAccum(roots, replaced, replaceFields)[1]) : Result.fail(new SchemaIssue.InvalidValue({ message: `${length} elements, got ${replaced.length}` }, replaced));
        },
    ) satisfies Optic.Traversal<Array.NonEmptyReadonlyArray<StructureElement>, Omit<StructureElement, 'kids'>>;

    static readonly read = Effect.fn('StructureElement.read')((document: PdfDocument) =>
        document
            .use('structure tree', (pdf): Result.Result<readonly StructureElement[], PdfError> => {
                const structure = pdf.getTrailer().get('Root', 'StructTreeRoot');
                return structure.isDictionary() ? Result.all(rooted(pdf, document.indices, structure)) : Result.succeed([]);
            })
            .pipe(Effect.flatMap(Effect.fromResult), Effect.map(Option.liftPredicate(Array.isReadonlyArrayNonEmpty))),
    );

    static readonly write = Effect.fn('StructureElement.write')(function* (document: PdfDocument, roots: Array.NonEmptyReadonlyArray<StructureElement>) {
        const elements = StructureElement.elementsOf(roots);
        yield* Effect.forEach(Array.dedupe(elements.flatMap(({ kids }) => kids.filter(Node.isAnyOf(['Content', 'Object'])).map(({ page: at }) => at))), (index) => Effect.scoped(document.page(index)), { discard: true });
        yield* Array.findFirst(elements, ({ name, role: resolved }) => Option.isSome(decodeRoleName(name)) && Option.isSome(resolved) && !Option.contains(resolved, name)).pipe(
            Option.map(({ name }) => Effect.fail(PdfError.of({ _tag: 'Invalid' }, `structure role ${name}`))),
            Effect.transposeOption,
        );
        const mappings = Array.dedupe(
            elements.flatMap(({ name, namespace, role: resolved }) =>
                Option.isSome(decodeRoleName(name))
                    ? []
                    : resolved.pipe(
                          Option.map((target) => ({ name, namespace, target })),
                          Option.toArray,
                      ),
            ),
        );
        yield* Array.findFirst(mappings, (entry, index) => mappings.some((other, at) => at !== index && other.name === entry.name && Equal.equals(other.namespace, entry.namespace))).pipe(
            Option.map((entry) => Effect.fail(PdfError.of({ _tag: 'Invalid' }, `structure role ${entry.name}`))),
            Effect.transposeOption,
        );
        const { structure, placed } = yield* document.use('structure tree', (pdf) => {
            const namespaces = new Map(
                Array.dedupe(Array.getSomes(elements.map(Struct.get('namespace')))).map(
                    (uri) =>
                        [
                            uri,
                            pdf.addObject({
                                Type: 'Namespace',
                                NS: pdf.newString(uri),
                                ...Record.getSomes<string, Written>({
                                    RoleMapNS: Option.map(
                                        Option.liftPredicate(
                                            mappings.filter((entry) => Equal.equals(entry.namespace, Option.some(uri))),
                                            Array.isReadonlyArrayNonEmpty,
                                        ),
                                        (held) => Record.fromEntries(held.map((entry) => [entry.name, pdf.newName(entry.target)])),
                                    ),
                                }),
                            }),
                        ] as const,
                ),
            );
            const created = pdf.createObject();
            return { structure: created, placed: roots.map((root) => place(pdf, { parent: created, namespaces }, root)) };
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
                Option.map((mark) => Effect.fail(PdfError.of({ _tag: 'Invalid' }, `structure marked content ${mark.mcid} on page ${mark.page + 1}`))),
            ),
        );
        yield* Effect.transposeOption(
            Option.fromUndefinedOr(
                Map.groupBy(ids, ([id]) => id)
                    .entries()
                    .find(([, group]) => group.length > 1),
            ).pipe(Option.map(([id]) => Effect.fail(PdfError.of({ _tag: 'Invalid' }, `structure element id ${id}`)))),
        );
        yield* document.use('structure tree', (pdf) => {
            const catalog = pdf.getTrailer().get('Root');
            const containers = holders.entries().toArray();
            document.indices.forEach((index) => {
                const leaf = pdf.findPage(index);
                leaf.delete('StructParents');
                PdfObject.items(leaf.get('Annots')).forEach((annotation) => {
                    annotation.delete('StructParent');
                });
                leaf.put('Tabs', 'S');
            });
            containers.forEach(([holder], key) => {
                pdf.newIndirect(holder).put('StructParents', key);
            });
            owned.forEach((entry, index) => {
                pdf.newIndirect(entry.object).put('StructParent', containers.length + index);
            });
            structure.writeObject({
                Type: 'StructTreeRoot',
                K: placed.map((entry) => entry.object),
                ParentTree: pdf.addObject({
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
                        (held) => Record.fromEntries(held.map((entry) => [entry.name, pdf.newName(entry.target)])),
                    ),
                    IDTree: Option.map(
                        Option.liftPredicate(
                            Array.sort(
                                ids,
                                Order.mapInput(Order.String, ([id]: readonly [string, PDFObject]) => id),
                            ),
                            Array.isReadonlyArrayNonEmpty,
                        ),
                        (held) => pdf.addObject({ Names: held.flatMap(([id, target]) => [pdf.newString(id), target]) }),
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
        });
    });
}

const Node = Schema.Union([StructureElement, Content, Referenced]).pipe(Schema.toTaggedUnion('_tag'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isName = Schema.is(Name);
const decodeScalar = Schema.decodeUnknownOption(Schema.Union([Schema.Finite, Schema.Boolean, Schema.String]));
const isDictionary = Schema.is(Dictionary);
const decodeReference = Schema.decodeUnknownOption(Reference);
const decodeOwner = Schema.decodeUnknownOption(Owner);
const decodeRoleName = Schema.decodeUnknownOption(Role);

const visited = (object: PDFObject, seen: HashSet.HashSet<number>): HashSet.HashSet<number> => (object.isIndirect() ? HashSet.add(seen, object.asIndirect()) : seen);

const replaceFields = (pending: readonly Omit<StructureElement, 'kids'>[], node: StructureElement): readonly [readonly Omit<StructureElement, 'kids'>[], StructureElement] => {
    const [left, kids] = Array.mapAccum(node.kids, pending.slice(1), (rest, kid): readonly [readonly Omit<StructureElement, 'kids'>[], StructureNode] => (Node.guards.Element(kid) ? replaceFields(rest, kid) : [rest, kid]));
    return [left, StructureElement.make({ ...(pending[0] ?? node), kids })];
};

const relocateNode = (node: StructureNode, place: { readonly page: (index: number) => Option.Option<number>; readonly object: (number: number) => number }): readonly StructureNode[] =>
    Node.match(node, {
        Element: (element) => {
            const kids = element.kids.flatMap((kid) => relocateNode(kid, place));
            return kids.length === 0 && element.kids.length > 0 ? [] : [StructureElement.make({ ...element, kids })];
        },
        Content: ({ page: from, mcid, stream }) => Option.toArray(place.page(from)).map((at) => Content.make({ page: at, mcid, stream: Option.map(stream, place.object) })),
        Object: ({ page: from, object }) => Option.toArray(place.page(from)).map((at) => Referenced.make({ page: at, object: place.object(object) })),
    });

// --- [READING]

const page = (tree: Tree, reference: PDFObject): Option.Option<number> => Option.fromUndefinedOr(tree.pages.get(reference.asIndirect()));

const value = (object: PDFObject, seen: HashSet.HashSet<number>): StructureValue =>
    Match.value(object).pipe(
        Match.withReturnType<StructureValue>(),
        Match.when(
            (candidate: PDFObject) => candidate.isIndirect() && HashSet.has(seen, candidate.asIndirect()),
            () => null,
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isName(),
            (name) => Name.make({ name: name.asName() }),
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isArray(),
            (array) => PdfObject.elements(array).map((item) => value(item, visited(array, seen))),
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isDictionary(),
            (dictionary) => Dictionary.make({ entries: Record.fromEntries(PdfObject.entries(dictionary).map(([key, item]) => [key, value(item, visited(dictionary, seen))])) }),
        ),
        Match.orElse((scalar) => decodeScalar(scalar.asJS({})).pipe(Option.getOrNull)),
    );

const rooted = (pdf: PDFDocument, indices: readonly number[], structure: PDFObject): readonly Result.Result<StructureElement, PdfError>[] => {
    const parents = new Map(PdfObject.numberTree(structure.get('ParentTree')));
    const owned = indices.flatMap((at) => {
        const key = pdf.findPage(at).get('StructParents');
        const listed = key.isInteger() ? parents.get(key.asNumber()) : undefined;
        return listed === undefined ? [] : PdfObject.items(listed).map((parent, mcid) => ({ element: parent.asIndirect(), mcid, page: at }));
    });
    const tree: Tree = {
        structure,
        pages: new Map(indices.map((index) => [pdf.findPage(index).asIndirect(), index])),
        annotations: new Map(indices.flatMap((index) => PdfObject.items(pdf.findPage(index).get('Annots')).map((annotation) => [annotation.asIndirect(), index] as const))),
        marks: Map.groupBy(owned, (mark) => mark.element),
    };
    return PdfObject.items(structure.get('K'))
        .filter((node) => node.get('S').isName())
        .map((node) => element(tree, { object: structure, page: Option.none(), seen: HashSet.empty() }, node));
};

const written = (document: PDFDocument, item: StructureValue): Written =>
    Match.value(item).pipe(
        Match.when(Predicate.isString, (string): Written => document.newString(string)),
        Match.when(
            (entry: StructureValue): entry is readonly StructureValue[] => Array.isArray(entry),
            (array): Written => array.map((entry) => written(document, entry)),
        ),
        Match.when(isName, ({ name }): Written => document.newName(name)),
        Match.when(isDictionary, ({ entries }): Written => Record.map(entries, (entry) => written(document, entry))),
        Match.orElse((scalar): Written => scalar),
    );

const role = (structure: PDFObject, visit: { readonly name: string; readonly namespace: Option.Option<PDFObject> }, seen: readonly { readonly name: string; readonly namespace: number }[]): Option.Option<Role> => {
    const key = { name: visit.name, namespace: visit.namespace.pipe(Option.match({ onNone: () => 0, onSome: (namespace) => namespace.asIndirect() })) };
    const standard = visit.namespace.pipe(Option.match({ onNone: () => true, onSome: (namespace) => PdfObject.text(namespace.get('NS')).pipe(Option.exists((uri) => STANDARD.has(uri))) }));
    return Array.contains(seen, key)
        ? Option.none()
        : (standard ? decodeRoleName(visit.name) : Option.none()).pipe(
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
        const at =
            number.isInteger() && mcid >= 0
                ? page(tree, reference.get('Pg')).pipe(
                      Option.orElse(() => parent.page),
                      Option.orElse(() =>
                          Option.fromUndefinedOr(tree.marks.get(parent.object.asIndirect())).pipe(
                              Option.flatMap(Array.findFirst((mark) => mark.mcid === mcid)),
                              Option.map((mark) => mark.page),
                          ),
                      ),
                  )
                : Option.none();
        return at.pipe(
            Option.map((resolvedPage) => Option.some<StructureNode>(Content.make({ page: resolvedPage, mcid, stream: Option.liftPredicate(reference.get('Stm'), (stream) => stream.isIndirect()).pipe(Option.map((stream) => stream.asIndirect())) }))),
            Result.fromOption(() => PdfError.of({ _tag: 'Malformed' }, `structure marked content ${mcid}`)),
        );
    },
    OBJR: (tree, parent, reference) => {
        const object = reference.get('Obj').asIndirect();
        const at =
            object > 0
                ? page(tree, reference.get('Pg')).pipe(
                      Option.orElse(() => Option.fromUndefinedOr(tree.annotations.get(object))),
                      Option.orElse(() => parent.page),
                  )
                : Option.none();
        return at.pipe(
            Option.map((resolvedPage) => Option.some<StructureNode>(Referenced.make({ page: resolvedPage, object }))),
            Result.fromOption(() => PdfError.of({ _tag: 'Malformed' }, `structure object ${object}`)),
        );
    },
} as const satisfies Record<typeof Reference.Type, (tree: Tree, parent: Parent, reference: PDFObject) => Result.Result<Option.Option<StructureNode>, PdfError>>;

const element = (tree: Tree, parent: Parent, object: PDFObject): Result.Result<StructureElement, PdfError> => {
    const name = object.get('S').asName();
    const scope = { object, page: page(tree, object.get('Pg')), seen: visited(object, parent.seen) };
    return Result.all({
        kids: Result.all(
            PdfObject.items(object.get('K')).map((node) =>
                Match.value({ integer: node.isInteger(), reference: PdfObject.name(node.get('Type')).pipe(Option.flatMap(decodeReference), Option.getOrUndefined), element: node.get('S').isName() && !HashSet.has(scope.seen, node.asIndirect()) }).pipe(
                    Match.when({ integer: true }, () => references.MCR(tree, scope, node)),
                    Match.when({ reference: Match.defined }, ({ reference }) => references[reference](tree, scope, node)),
                    Match.when({ element: true }, () => Result.map(element(tree, scope, node), Option.some<StructureNode>)),
                    Match.orElse(() => Result.succeedNone),
                ),
            ),
        ),
        found: Result.all(
            [...PdfObject.items(object.get('C')).flatMap((held) => PdfObject.name(held).pipe(Option.match({ onNone: () => [], onSome: (key) => PdfObject.items(tree.structure.get('ClassMap', key)) }))), ...PdfObject.items(object.get('A'))]
                .values()
                .filter((candidate) => candidate.isDictionary())
                .map((dictionary) => {
                    const owner = PdfObject.name(dictionary.get('O'));
                    return owner.pipe(
                        Option.flatMap(decodeOwner),
                        Option.map((decoded) => Attribute.make({ owner: decoded, values: Record.remove(Record.fromEntries(PdfObject.entries(dictionary).map(([key, item]) => [key, value(item, visited(dictionary, HashSet.empty()))])), 'O') })),
                        Result.fromOption(() => PdfError.of({ _tag: 'Malformed' }, owner.pipe(Option.match({ onNone: () => 'structure attribute owner', onSome: (held) => `structure attribute owner ${held}` })))),
                    );
                })
                .toArray(),
        ),
    }).pipe(
        Result.map(({ kids, found }) =>
            StructureElement.make({
                role: role(tree.structure, { name, namespace: Option.liftPredicate(object.get('NS'), (namespace) => namespace.isDictionary()) }, []),
                name,
                namespace: PdfObject.text(object.get('NS', 'NS')),
                ...Record.map(TEXTS, (key) => PdfObject.text(object.get(key))),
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

// --- [WRITING]

const place = (
    document: PDFDocument,
    scope: { readonly parent: PDFObject; readonly namespaces: ReadonlyMap<string, PDFObject> },
    node: StructureElement,
): { readonly object: PDFObject; readonly marks: readonly { readonly holder: number; readonly page: number; readonly mcid: number; readonly element: PDFObject }[]; readonly owned: readonly { readonly object: number; readonly element: PDFObject }[]; readonly ids: readonly (readonly [string, PDFObject])[] } => {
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { StructureElement };
