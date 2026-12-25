import { Array, DateTime, Equal, Option, pipe, Record, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';
import type { CheckOnlyLevel, Level } from 'kura-pdf-wasm';
import type { ValidationProfile } from '#/conformance/page-validation';

// --- [VALUES] --------------------------------------------------------------------------

const ROLES = {
    Part: { valueType: 'Integer', noun: 'part', value: ({ part }) => Option.some(`${part}`) },
    Conformance: { valueType: 'Text', noun: 'conformance level', value: ({ conformance }) => Option.map(conformance, String.toUpperCase) },
    Version: { valueType: 'Text', noun: 'version', value: ({ designation }) => Option.some(designation) },
    Revision: { valueType: 'Integer', noun: 'revision year', value: ({ edition }) => Option.map(edition, (year) => `${year}`) },
} as const satisfies Record<string, { readonly valueType: string; readonly noun: string; readonly value: (identified: { readonly part: number; readonly conformance: Option.Option<string>; readonly designation: string; readonly edition: Option.Option<number> }) => Option.Option<string> }>;

const FAMILIES = {
    A: {
        levelPrefix: '',
        parts: { 1: ['a', 'b'], 2: ['a', 'b', 'u'], 3: ['a', 'b', 'u'], 4: ['', 'e', 'f'] },
        namespace: 'http://www.aiim.org/pdfa/ns/id/',
        prefix: 'pdfaid',
        properties: { part: 'Part', conformance: 'Conformance', rev: 'Revision' },
        modificationKey: Option.none<string>(),
        editions: new Map([[4, 2020]]),
        partsNeedingSchema: [1, 2, 3],
    },
    X: {
        levelPrefix: 'x',
        parts: { 1: ['a'], 3: [''], 4: ['', 'p'], 5: ['g', 'n', 'pg'], 6: ['', 'n', 'p'] },
        namespace: 'http://www.npes.org/pdfx/ns/id/',
        prefix: 'pdfxid',
        properties: { GTS_PDFXVersion: 'Version' },
        modificationKey: Option.none<string>(),
        editions: new Map([
            [1, 2003],
            [3, 2003],
        ]),
        partsNeedingSchema: [],
    },
    E: { levelPrefix: 'e', parts: { 1: [''] }, namespace: 'http://www.aiim.org/pdfe/ns/id/', prefix: 'pdfe', properties: { ISO_PDFEVersion: 'Version' }, modificationKey: Option.none<string>(), editions: new Map<number, number>(), partsNeedingSchema: [] },
    VT: {
        levelPrefix: 'vt',
        parts: { 1: [''], 2: [''], 3: [''] },
        namespace: 'http://www.npes.org/pdfvt/ns/id/',
        prefix: 'pdfvtid',
        properties: { GTS_PDFVTVersion: 'Version', GTS_PDFVTRev: 'Revision', rev: 'Revision' },
        modificationKey: Option.some('GTS_PDFVTModDate'),
        editions: new Map([[3, 2020]]),
        partsNeedingSchema: [],
    },
    UA: { levelPrefix: 'ua', parts: { 1: [''], 2: [''] }, namespace: 'http://www.aiim.org/pdfua/ns/id/', prefix: 'pdfuaid', properties: { part: 'Part', rev: 'Revision' }, modificationKey: Option.none<string>(), editions: new Map([[2, 2024]]), partsNeedingSchema: [] },
} as const satisfies Record<
    string,
    Families[string] & { readonly namespace: string; readonly prefix: string; readonly properties: Record.ReadonlyRecord<string, keyof typeof ROLES>; readonly modificationKey: Option.Option<string>; readonly editions: ReadonlyMap<number, number>; readonly partsNeedingSchema: readonly number[] }
>;

// --- [TYPES] ---------------------------------------------------------------------------

type Levels = Exclude<Level, 'none'> | CheckOnlyLevel | `${ValidationProfile}` | 'ua2';

type Families = Record.ReadonlyRecord<string, { readonly levelPrefix: string; readonly parts: Record.ReadonlyRecord<string, readonly string[]> }>;

type Facts<F extends Families> = {
    readonly [K in keyof F & string as { readonly [P in keyof F[K]['parts'] & (string | number)]: `${F[K]['levelPrefix']}${P}${F[K]['parts'][P][number]}` }[keyof F[K]['parts'] & (string | number)]]: { readonly family: K; readonly part: number; readonly conformance: Option.Option<string> };
};

const { levels, attributes } = pipe(
    FAMILIES,
    Struct.lambda<<F extends Families>(families: F) => { readonly levels: readonly (keyof Facts<F>)[]; readonly attributes: Facts<F> }>((families) => {
        const spelled = Record.toEntries(families).flatMap(([family, { levelPrefix, parts }]) =>
            Record.toEntries(parts).flatMap(([part, conformances]) => conformances.map((conformance) => [`${levelPrefix}${part}${conformance}`, { family, part: Number(part), conformance: Option.liftPredicate(conformance, String.isNonEmpty) }] as const)),
        );
        return { levels: spelled.map(([level]) => level), attributes: Record.fromEntries(spelled) };
    }),
);

const Literals = Schema.Literals<[Levels, (typeof levels)[number]] extends [(typeof levels)[number], Levels] ? typeof levels : never>(levels);

const Timestamp = Schema.String.pipe(Schema.decodeTo(Schema.DateTimeUtc, { decode: SchemaGetter.dateTimeUtcFromInput(), encode: SchemaGetter.transform((instant) => DateTime.formatIso(instant).replace(/\.\d+Z$/v, 'Z')) }));

const designation = (standard: typeof Literals.Type) => {
    const { family, part, conformance } = attributes[standard];
    const name = `PDF/${family}-${part}${Option.getOrElse(conformance, () => '')}`;
    const { editions, properties } = FAMILIES[family];
    return Record.values<string, keyof typeof ROLES>(properties).includes('Revision') ? name : UndefinedOr.match(editions.get(part), { onUndefined: () => name, onDefined: (year) => `${name}:${year}` });
};

type Standard = typeof Standard.Type;

const Standard = Object.assign(Literals, {
    Timestamp,
    attributes,
    designation,
    of: (claim: { readonly namespace: string; readonly properties: Record.ReadonlyRecord<string, string> }) =>
        Array.findFirst(levels, (standard) => {
            const { namespace, properties } = identification(standard);
            return namespace === claim.namespace && Record.every(properties, (value, key) => Equal.equals(value, Record.get(claim.properties, key)));
        }),
    claim: (standard: typeof Literals.Type, time: DateTime.Utc) => {
        const { properties, ...binding } = identification(standard);
        const modificationProperty = FAMILIES[attributes[standard].family].modificationKey.pipe(
            Option.toArray,
            Record.fromIterableWith((key) => [key, encodeTimestamp(time)]),
        );
        return { ...binding, properties: { ...Record.getSomes(properties), ...modificationProperty } };
    },
    extensionSchemas: (standards: readonly (typeof Literals.Type)[]) => {
        const claimed = standards.map((standard) => attributes[standard]);
        return pipe(
            claimed.filter(({ family }) => claimed.some((other) => other.family !== family && Array.contains(FAMILIES[other.family].partsNeedingSchema, other.part))),
            Array.dedupeWith((left, right) => left.family === right.family),
            Array.map(({ family }) => {
                const { namespace, prefix, properties, modificationKey } = FAMILIES[family];
                return {
                    schema: `PDF/${family} identification schema`,
                    namespaceURI: namespace,
                    prefix,
                    property: [
                        ...Record.collect<string, keyof typeof ROLES, { readonly name: string; readonly valueType: string; readonly noun: string }>(properties, (name, role) => ({ name, valueType: ROLES[role].valueType, noun: ROLES[role].noun })),
                        ...modificationKey.pipe(
                            Option.map((name) => ({ name, valueType: 'Date', noun: 'modification date' })),
                            Option.toArray,
                        ),
                    ].map(({ name, valueType, noun }) => ({ name, valueType, category: 'internal', description: `PDF/${family} ${noun}` })),
                };
            }),
        );
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeTimestamp = Schema.encodeSync(Timestamp);

const identification = (standard: typeof Literals.Type) => {
    const { family, part, conformance } = attributes[standard];
    const { namespace, prefix, properties, editions } = FAMILIES[family];
    const identified = { part, conformance, designation: designation(standard), edition: Option.fromUndefinedOr(editions.get(part)) };
    return { namespace, prefix, properties: Record.map<string, keyof typeof ROLES, Option.Option<string>>(properties, (role) => ROLES[role].value(identified)) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Standard };
