import { Array, Effect, Function, HashSet, Match, Number, Optic, Option, Order, Predicate, Record, Result, Schema, SchemaIssue, Struct } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import type { PdfDocument } from '#/document';
import { PdfError } from '#/errors';
import { Role } from '#/interchange/role';
import { PdfObject } from '#/object';

// --- [VALUES] --------------------------------------------------------------------------

const STANDARD = new Set(['http://iso.org/pdf/ssn', 'http://iso.org/pdf2/ssn']);
const TEXTS = { title: 'T', alt: 'Alt', actualText: 'ActualText', expansion: 'E', language: 'Lang', id: 'ID' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Written = PDFObject | number | boolean | null | readonly Written[] | { readonly [key: string]: Written };

type Tree = { readonly structure: PDFObject; readonly pages: ReadonlyMap<number, number>; readonly annotations: ReadonlyMap<number, number>; readonly marks: ReadonlyMap<number, readonly { readonly mcid: number; readonly page: number }[]> };

type Parent = { readonly object: PDFObject; readonly page: Option.Option<number>; readonly visited: HashSet.HashSet<number> };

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
                return structure.isDictionary() ? Result.all(readRoots(pdf, document.indices, structure)) : Result.succeed([]);
            })
            .pipe(Effect.flatMap(Effect.fromResult), Effect.map(Option.liftPredicate(Array.isReadonlyArrayNonEmpty))),
    );

    static readonly write = Effect.fn('StructureElement.write')(function* (document: PdfDocument, roots: Array.NonEmptyReadonlyArray<StructureElement>) {
        const elements = StructureElement.elementsOf(roots);
        yield* Effect.forEach(Array.dedupe(elements.flatMap(({ kids }) => kids.filter(Node.isAnyOf(['Content', 'Object'])).map(Struct.get('page')))), (index) => Effect.scoped(document.page(index)), { discard: true });
        const names = elements.map(({ name, namespace, role }) => ({ name, namespace: Option.getOrUndefined(namespace), role, standard: decodeRoleName(name) }));
        const mappings = Map.groupBy(Array.dedupe(names.flatMap(({ name, namespace, role, standard }) => (Option.isSome(standard) ? [] : Option.toArray(role).map((target) => ({ name, namespace, target }))))), ({ namespace }) => namespace);
        yield* Option.firstSomeOf([
            Array.findFirst(names, ({ name, role, standard }) => Option.isSome(standard) && Option.exists(role, (target) => target !== name)).pipe(Option.map(({ name }) => `structure role ${name}`)),
            Array.findFirst(mappings.values(), (group) => findRepeated(group, Struct.get('name'))).pipe(Option.map(({ name }) => `structure role ${name}`)),
            Array.findFirst(
                Map.groupBy(
                    elements.flatMap(({ kids }) => kids.filter(Node.guards.Content)),
                    ({ page, stream }) => Option.getOrElse(stream, () => `page ${page}`),
                ).values(),
                (group) => findRepeated(group, Struct.get('mcid')),
            ).pipe(Option.map(({ mcid, page }) => `structure marked content ${mcid} on page ${page + 1}`)),
            findRepeated(Array.getSomes(elements.map(Struct.get('id'))), Function.identity).pipe(Option.map((id) => `structure element id ${id}`)),
        ]).pipe(
            Option.map((subject) => Effect.fail(PdfError.of({ _tag: 'Invalid' }, subject))),
            Effect.transposeOption,
        );
        yield* document.use('structure tree', (pdf) => {
            const catalog = pdf.getTrailer().get('Root');
            const structure = pdf.createObject();
            const roles = (namespace: string | undefined) => Option.map(Option.fromUndefinedOr(mappings.get(namespace)), (group): Written => Record.fromIterableWith(group, ({ name, target }) => [name, pdf.newName(target)]));
            const namespaces = new Map(Array.dedupe(Array.getSomes(elements.map(Struct.get('namespace')))).map((uri) => [uri, pdf.addObject({ Type: 'Namespace', NS: pdf.newString(uri), ...Record.getSomes({ RoleMapNS: roles(uri) }) })] as const));
            const trees = roots.map((root) => writeElement(pdf, { parent: structure, namespaces }, root));
            const objects = trees.flat();
            const holders = Map.groupBy(
                objects.flatMap(({ element: { kids }, object }) => kids.filter(Node.guards.Content).map(({ page, mcid, stream }) => ({ holder: Option.getOrElse(stream, () => pdf.findPage(page).asIndirect()), mcid, object }))),
                ({ holder }) => holder,
            );
            const owned = objects.flatMap(({ element: { kids }, object }) => kids.filter(Node.guards.Object).map((kid) => ({ owner: kid.object, object })));
            const ids = Array.sortWith(
                objects.flatMap(({ element: { id }, object }) => Option.toArray(id).map((text) => ({ text, object }))),
                Struct.get('text'),
                Order.String,
            );
            document.indices.forEach((index) => {
                const leaf = pdf.findPage(index);
                leaf.delete('StructParents');
                PdfObject.items(leaf.get('Annots')).forEach((annotation) => {
                    annotation.delete('StructParent');
                });
                leaf.put('Tabs', 'S');
            });
            holders.keys().forEach((holder, key) => {
                pdf.newIndirect(holder).put('StructParents', key);
            });
            owned.forEach(({ owner }, index) => {
                pdf.newIndirect(owner).put('StructParent', holders.size + index);
            });
            structure.writeObject({
                Type: 'StructTreeRoot',
                K: trees.map(([root]) => root.object),
                ParentTree: pdf.addObject({
                    Nums: [
                        ...holders.values().flatMap((group, key) => {
                            const byMcid = new Map(group.map(({ mcid, object }) => [mcid, object]));
                            return [key, Array.makeBy(1 + group.reduce((last, { mcid }) => Number.max(last, mcid), 0), (mcid) => byMcid.get(mcid) ?? null)];
                        }),
                        ...owned.flatMap(({ object }, index) => [holders.size + index, object]),
                    ],
                }),
                ParentTreeNextKey: holders.size + owned.length,
                ...Record.getSomes({ RoleMap: roles(undefined), IDTree: Option.map(Option.liftPredicate(ids, Array.isReadonlyArrayNonEmpty), (entries): Written => pdf.addObject({ Names: entries.flatMap(({ text, object }) => [pdf.newString(text), object]) })) }),
            });
            catalog.put('StructTreeRoot', structure);
            PdfObject.dictionary(catalog, 'MarkInfo').put('Marked', true);
        });
    });
}

const Node = Schema.Union([StructureElement, Content, Referenced]).pipe(Schema.toTaggedUnion('_tag'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isName = Schema.is(Name);
const decodeScalar = Schema.decodeUnknownOption(Schema.Union([Schema.Finite, Schema.Boolean, Schema.String]));
const isDictionary = Schema.is(Dictionary);
const decodeReference = Schema.decodeUnknownOption(Reference);
const decodeContent = Schema.decodeOption(Schema.toType(Content));
const decodeOwner = Schema.decodeUnknownOption(Owner);
const decodeRoleName = Schema.decodeUnknownOption(Role);

const findRepeated = <A>(items: Iterable<A>, key: (item: A) => string | number): Option.Option<A> => Array.findFirst(Map.groupBy(items, key).values(), ([, second]) => Option.fromUndefinedOr(second));

const withVisited = (object: PDFObject, visited: HashSet.HashSet<number>): HashSet.HashSet<number> => (object.isIndirect() ? HashSet.add(visited, object.asIndirect()) : visited);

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
        Content: ({ page, mcid, stream }) => Option.toArray(place.page(page)).map((index) => Content.make({ page: index, mcid, stream: Option.map(stream, place.object) })),
        Object: ({ page, object }) => Option.toArray(place.page(page)).map((index) => Referenced.make({ page: index, object: place.object(object) })),
    });

// --- [READING]

const findPageIndex = (tree: Tree, reference: PDFObject): Option.Option<number> => Option.fromUndefinedOr(tree.pages.get(reference.asIndirect()));

const readValue = (object: PDFObject, visited: HashSet.HashSet<number>): StructureValue =>
    Match.value(object).pipe(
        Match.withReturnType<StructureValue>(),
        Match.when(
            (candidate: PDFObject) => candidate.isIndirect() && HashSet.has(visited, candidate.asIndirect()),
            () => null,
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isName(),
            (name) => Name.make({ name: name.asName() }),
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isArray(),
            (array) => PdfObject.elements(array).map((item) => readValue(item, withVisited(array, visited))),
        ),
        Match.when(
            (candidate: PDFObject) => candidate.isDictionary(),
            (dictionary) => Dictionary.make({ entries: Record.fromEntries(PdfObject.entries(dictionary).map(([key, item]) => [key, readValue(item, withVisited(dictionary, visited))])) }),
        ),
        Match.orElse((scalar) => decodeScalar(scalar.asJS({})).pipe(Option.getOrNull)),
    );

const readRoots = (pdf: PDFDocument, indices: readonly number[], structure: PDFObject): readonly Result.Result<StructureElement, PdfError>[] => {
    const parents = new Map(PdfObject.numberTree(structure.get('ParentTree')));
    const owned = indices.flatMap((index) => {
        const key = pdf.findPage(index).get('StructParents');
        const parentElements = key.isInteger() ? parents.get(key.asNumber()) : undefined;
        return parentElements === undefined ? [] : PdfObject.items(parentElements).map((parent, mcid) => ({ element: parent.asIndirect(), mcid, page: index }));
    });
    const tree: Tree = {
        structure,
        pages: new Map(indices.map((index) => [pdf.findPage(index).asIndirect(), index])),
        annotations: new Map(indices.flatMap((index) => PdfObject.items(pdf.findPage(index).get('Annots')).map((annotation) => [annotation.asIndirect(), index] as const))),
        marks: Map.groupBy(owned, (mark) => mark.element),
    };
    return PdfObject.items(structure.get('K'))
        .filter((node) => node.get('S').isName())
        .map((node) => readElement(tree, { object: structure, page: Option.none(), visited: HashSet.empty() }, node));
};

const writeValue = (document: PDFDocument, item: StructureValue): Written =>
    Match.value(item).pipe(
        Match.when(Predicate.isString, (string): Written => document.newString(string)),
        Match.when(
            (entry: StructureValue): entry is readonly StructureValue[] => Array.isArray(entry),
            (array): Written => array.map((entry) => writeValue(document, entry)),
        ),
        Match.when(isName, ({ name }): Written => document.newName(name)),
        Match.when(isDictionary, ({ entries }): Written => Record.map(entries, (entry) => writeValue(document, entry))),
        Match.orElse((scalar): Written => scalar),
    );

const resolveRole = (structure: PDFObject, visit: { readonly name: string; readonly namespace: Option.Option<PDFObject> }, visited: readonly { readonly name: string; readonly namespace: number }[] = []): Option.Option<Role> => {
    const { id, isStandard, mapping } = Option.match(visit.namespace, {
        onNone: () => ({ id: 0, isStandard: true, mapping: structure.get('RoleMap', visit.name) }),
        onSome: (namespace) => ({ id: namespace.asIndirect(), isStandard: Option.exists(PdfObject.text(namespace.get('NS')), (uri) => STANDARD.has(uri)), mapping: namespace.get('RoleMapNS', visit.name) }),
    });
    const key = { name: visit.name, namespace: id };
    const [target, targetNamespace] = PdfObject.items(mapping);
    return Array.contains(visited, key)
        ? Option.none()
        : Option.orElse(isStandard ? decodeRoleName(visit.name) : Option.none(), () =>
              Option.fromUndefinedOr(target).pipe(
                  Option.flatMap(PdfObject.name),
                  Option.flatMap((name) => resolveRole(structure, { name, namespace: Option.fromUndefinedOr(targetNamespace).pipe(Option.filter((namespace) => namespace.isDictionary())) }, [...visited, key])),
              ),
          );
};

const references = {
    MCR: (tree, parent, reference) => {
        const number = reference.isInteger() ? reference : reference.get('MCID');
        const mcid = number.asNumber();
        return Option.firstSomeOf([findPageIndex(tree, reference.get('Pg')), parent.page, Option.map(Option.fromUndefinedOr(tree.marks.get(parent.object.asIndirect())?.find((mark) => mark.mcid === mcid)), (mark) => mark.page)]).pipe(
            Option.flatMap((index) =>
                number.isInteger()
                    ? decodeContent({
                          _tag: 'Content',
                          page: index,
                          mcid,
                          stream: Option.map(
                              Option.liftPredicate(reference.get('Stm'), (stream) => stream.isIndirect()),
                              (stream) => stream.asIndirect(),
                          ),
                      })
                    : Option.none(),
            ),
            Result.fromOption(() => PdfError.of({ _tag: 'Malformed' }, `structure marked content ${mcid}`)),
        );
    },
    OBJR: (tree, parent, reference) => {
        const object = reference.get('Obj').asIndirect();
        return Option.firstSomeOf([findPageIndex(tree, reference.get('Pg')), Option.fromUndefinedOr(tree.annotations.get(object)), parent.page]).pipe(
            Option.flatMap((index) => (object > 0 ? Option.some(Referenced.make({ page: index, object })) : Option.none())),
            Result.fromOption(() => PdfError.of({ _tag: 'Malformed' }, `structure object ${object}`)),
        );
    },
} as const satisfies Record<typeof Reference.Type, (tree: Tree, parent: Parent, reference: PDFObject) => Result.Result<StructureNode, PdfError>>;

const readAttribute = (dictionary: PDFObject): Result.Result<typeof Attribute.Type, PdfError> => {
    const owner = PdfObject.name(dictionary.get('O'));
    return Option.flatMap(owner, decodeOwner).pipe(
        Option.map((decoded) => Attribute.make({ owner: decoded, values: Record.fromEntries(PdfObject.entries(dictionary).flatMap(([key, item]) => (key === 'O' ? [] : [[key, readValue(item, withVisited(dictionary, HashSet.empty()))] as const]))) })),
        Result.fromOption(() => PdfError.of({ _tag: 'Malformed' }, ['structure attribute owner', ...Option.toArray(owner)].join(' '))),
    );
};

const readElement = (tree: Tree, parent: Parent, object: PDFObject): Result.Result<StructureElement, PdfError> => {
    const name = object.get('S').asName();
    const scope = { object, page: findPageIndex(tree, object.get('Pg')), visited: withVisited(object, parent.visited) };
    const classes = PdfObject.items(object.get('C')).flatMap((entry) => Option.toArray(PdfObject.name(entry)).flatMap((key) => PdfObject.items(tree.structure.get('ClassMap', key))));
    return Result.all({
        kids: Result.all(
            PdfObject.items(object.get('K')).flatMap((node): readonly Result.Result<StructureNode, PdfError>[] =>
                Option.match(node.isInteger() ? Option.some('MCR' as const) : Option.flatMap(PdfObject.name(node.get('Type')), decodeReference), {
                    onNone: () => (node.get('S').isName() && !HashSet.has(scope.visited, node.asIndirect()) ? [readElement(tree, scope, node)] : []),
                    onSome: (reference) => [references[reference](tree, scope, node)],
                }),
            ),
        ),
        attributes: Result.all([...classes, ...PdfObject.items(object.get('A'))].filter((dictionary) => dictionary.isDictionary()).map(readAttribute)),
    }).pipe(
        Result.map(({ kids, attributes }) => {
            const [standard, namespaced] = Array.partition(attributes, (attribute) => (attribute.owner === 'NSO' ? Result.fail(attribute) : Result.succeed(attribute)));
            return StructureElement.make({
                role: resolveRole(tree.structure, { name, namespace: Option.liftPredicate(object.get('NS'), (namespace) => namespace.isDictionary()) }),
                name,
                namespace: PdfObject.text(object.get('NS', 'NS')),
                ...Record.map(TEXTS, (key) => PdfObject.text(object.get(key))),
                attributes: [
                    ...Map.groupBy(standard, ({ owner }) => owner)
                        .entries()
                        .map(([owner, group]) => Attribute.make({ owner, values: Record.fromEntries(group.flatMap(({ values }) => Record.toEntries(values))) })),
                    ...namespaced,
                ],
                kids,
            });
        }),
    );
};

// --- [WRITING]

const writeElement = (document: PDFDocument, scope: { readonly parent: PDFObject; readonly namespaces: ReadonlyMap<string, PDFObject> }, node: StructureElement): Array.NonEmptyReadonlyArray<{ readonly element: StructureElement; readonly object: PDFObject }> => {
    const first = Option.map(
        Array.findFirst(node.kids.filter(Node.guards.Content), ({ stream }) => Option.isNone(stream)),
        Struct.get('page'),
    );
    const object = document.addObject({
        Type: 'StructElem',
        S: document.newName(node.name),
        P: scope.parent,
        ...Record.getSomes<string, Written>({
            NS: Option.flatMapNullishOr(node.namespace, (uri) => scope.namespaces.get(uri)),
            Pg: Option.map(first, (index) => document.findPage(index)),
            A: Option.map(Option.liftPredicate(node.attributes, Array.isReadonlyArrayNonEmpty), (attributes) => attributes.map(({ owner, values }) => ({ O: document.newName(owner), ...Record.map(values, (entry) => writeValue(document, entry)) }))),
            ...Record.map(
                Struct.renameKeys(Struct.pick(node, Struct.keys(TEXTS)), TEXTS),
                Option.map((string: string) => document.newString(string)),
            ),
        }),
    });
    const kids = node.kids.map((kid): { readonly reference: unknown; readonly elements: readonly ReturnType<typeof writeElement>[number][] } =>
        Node.match(kid, {
            Element: (child) => {
                const elements = writeElement(document, { ...scope, parent: object }, child);
                return { reference: elements[0].object, elements };
            },
            Content: ({ page, mcid, stream }) => ({ reference: Option.isNone(stream) && Option.contains(first, page) ? mcid : { Type: 'MCR', Pg: document.findPage(page), MCID: mcid, ...Record.getSomes({ Stm: Option.map(stream, (number) => document.newIndirect(number)) }) }, elements: [] }),
            Object: ({ page, object: number }) => ({ reference: { Type: 'OBJR', Pg: document.findPage(page), Obj: document.newIndirect(number) }, elements: [] }),
        }),
    );
    object.put('K', kids.map(Struct.get('reference')));
    return [{ element: node, object }, ...kids.flatMap(Struct.get('elements'))];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { StructureElement };
