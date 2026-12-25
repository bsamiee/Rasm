import { Array, Chunk, DateTime, Effect, HashSet, MutableRef, Option, pipe, Predicate, Record, Schema, SchemaGetter, SchemaIssue } from 'effect';
import type { PDFObject } from 'mupdf';

// --- [VALUES] --------------------------------------------------------------------------

const DATE = /^(?:D:)?(?<year>\d{4})(?<month>\d{2})?(?<day>\d{2})?(?<hour>\d{2})?(?<minute>\d{2})?(?<second>\d{2})?(?:(?<zone>[+\-Z])(?<zoneHour>\d{2})?'?(?<zoneMinute>\d{2})?'?)?$/v;
const ZONES: Record.ReadonlyRecord<string, number> = { '+': 1, '-': -1, Z: 0 };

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

const tree = (node: PDFObject, leaves: 'Names' | 'Nums', seen: HashSet.HashSet<number> = HashSet.empty()): readonly (readonly [PDFObject, PDFObject])[] => {
    const visited = node.isIndirect() ? HashSet.add(seen, node.asIndirect()) : seen;
    return node.isDictionary() ? [...Array.chunksOf(elements(node.get(leaves)), 2).flatMap(([key, value]) => (value === undefined ? [] : [[key, value] as const])), ...elements(node.get('Kids')).flatMap((kid) => (!kid.isIndirect() || !HashSet.has(visited, kid.asIndirect()) ? tree(kid, leaves, visited) : []))] : [];
};

const operand = new Intl.NumberFormat('en-US', { useGrouping: false, maximumFractionDigits: 5 });

const PdfObject = {
    Date: Schema.String.pipe(
        Schema.decodeTo(Schema.DateTimeUtc, {
            decode: SchemaGetter.transformEffect((text, options) =>
                pipe(
                    Option.fromNullishOr(DATE.exec(text)?.groups),
                    Option.flatMap(({ zone = 'Z', zoneHour = '0', zoneMinute = '0', ...parts }) =>
                        Option.all({ local: DateTime.make(Record.map(Record.filter(parts, Predicate.isNotUndefined), Number)), sign: Record.get(ZONES, zone) }).pipe(Option.map(({ local, sign }) => DateTime.subtract(local, { minutes: sign * (Number(zoneHour) * 60 + Number(zoneMinute)) }))),
                    ),
                    Effect.fromOption,
                    Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'ISO 32000-2 date' }, text, options)),
                ),
            ),
            encode: SchemaGetter.transform((instant) => {
                const { year, month, day, hour, minute, second } = DateTime.toPartsUtc(instant);
                return `D:${[year, month, day, hour, minute, second].map((part, index) => `${part}`.padStart(index === 0 ? 4 : 2, '0')).join('')}Z`;
            }),
        }),
    ),
    operands: (values: Iterable<number>): string => Array.fromIterable(values).map(operand.format).join(' '),
    elements,
    items: (value: PDFObject): readonly PDFObject[] => present(value).pipe(Option.match({ onNone: Array.empty, onSome: (held) => (held.isArray() ? elements(held) : [held]) })),
    pairs,
    entries: (container: PDFObject): readonly (readonly [string, PDFObject])[] => pairs(container).map(([key, value]) => [`${key}`, value] as const),
    names: (array: PDFObject): readonly string[] => elements(array).map((item) => item.asName()),
    present,
    text: (value: PDFObject): Option.Option<string> => Option.liftPredicate(value, (held) => held.isString()).pipe(Option.map((held) => held.asString())),
    named: (value: PDFObject): Option.Option<string> => Option.liftPredicate(value, (held) => held.isName()).pipe(Option.map((held) => held.asName())),
    isSame: (left: PDFObject, right: PDFObject): boolean => left.isIndirect() && right.isIndirect() && left.asIndirect() === right.asIndirect(),
    dictionary: (owner: PDFObject, key: string): PDFObject =>
        Option.getOrElse(
            Option.liftPredicate(owner.getInheritable(key), (found) => found.isDictionary()),
            () => {
                owner.put(key, {});
                return owner.get(key);
            },
        ),
    ensure: (owner: PDFObject, key: string, make: () => PDFObject): PDFObject =>
        present(owner.get(key)).pipe(
            Option.getOrElse(() => {
                const made = make();
                owner.put(key, made);
                return made;
            }),
        ),
    numberTree: (node: PDFObject): readonly (readonly [number, PDFObject])[] => tree(node, 'Nums').flatMap(([key, value]) => (key.isInteger() ? [[key.asNumber(), value] as const] : [])),
    nameTree: (node: PDFObject): readonly (readonly [PDFObject, PDFObject])[] => tree(node, 'Names').filter(([key]) => key.isString()),
    put: (target: PDFObject, values: Record.ReadonlyRecord<string, unknown>): void =>
        Record.toEntries(values).forEach(([key, value]) => {
            target.put(key, value);
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfObject };
