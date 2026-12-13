import { Array, Chunk, HashSet, MutableRef, Option } from 'effect';
import type { PDFObject } from 'mupdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const elements = (array: PDFObject): readonly PDFObject[] =>
    Array.allocate(array.length)
        .keys()
        .map((index) => array.get(index))
        .toArray();

const pairs = (container: PDFObject): readonly (readonly [string | number, PDFObject])[] => {
    const held = MutableRef.make(Chunk.empty<readonly [string | number, PDFObject]>());
    container.forEach((value, key) => {
        MutableRef.update(held, Chunk.append([key, value] as const));
    });
    return held.pipe(MutableRef.get, Chunk.toReadonlyArray);
};

const present = (value: PDFObject): Option.Option<PDFObject> => Option.liftPredicate(value, (held) => !held.isNull());

const numberTree = (node: PDFObject, seen: HashSet.HashSet<number> = HashSet.empty()): readonly (readonly [number, PDFObject])[] => {
    const visited = node.isIndirect() ? HashSet.add(seen, node.asIndirect()) : seen;
    return node.isDictionary()
        ? [
              ...Array.chunksOf(elements(node.get('Nums')), 2).flatMap(([key, value]) => (key.isInteger() && value !== undefined ? [[key.asNumber(), value] as const] : [])),
              ...elements(node.get('Kids'))
                  .filter((kid) => !(kid.isIndirect() && HashSet.has(visited, kid.asIndirect())))
                  .flatMap((kid) => numberTree(kid, visited)),
          ]
        : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfObject = {
    elements,
    items: (value: PDFObject): readonly PDFObject[] =>
        Option.liftPredicate(value, (held) => !held.isNull()).pipe(
            Option.match({
                onNone: Array.empty,
                onSome: (held) => (held.isArray() ? elements(held) : [held]),
            }),
        ),
    pairs,
    entries: (container: PDFObject): readonly (readonly [string, PDFObject])[] => pairs(container).map(([key, value]) => [`${key}`, value] as const),
    names: (array: PDFObject): readonly string[] => elements(array).map((item) => item.asName()),
    present,
    text: (value: PDFObject): Option.Option<string> => Option.liftPredicate(value, (held) => held.isString()).pipe(Option.map((held) => held.asString())),
    named: (value: PDFObject): Option.Option<string> => Option.liftPredicate(value, (held) => held.isName()).pipe(Option.map((held) => held.asName())),
    ensure: (owner: PDFObject, key: string, make: () => PDFObject): PDFObject =>
        present(owner.get(key)).pipe(
            Option.getOrElse(() => {
                const made = make();
                owner.put(key, made);
                return made;
            }),
        ),
    numberTree,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfObject };
