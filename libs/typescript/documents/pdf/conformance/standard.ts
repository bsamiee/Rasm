import { Array, DateTime, Effect, Equal, Option, pipe, Record, Schema, SchemaGetter, SchemaIssue, String } from 'effect';
import type { CheckOnlyLevel, Level } from 'kura-pdf-wasm';
import type { ValidationProfile } from 'page-validation-wasm';

// --- [TYPES] ---------------------------------------------------------------------------

type Levels = Exclude<Level, 'none'> | CheckOnlyLevel | `${ValidationProfile}` | 'ua2';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROLES = {
    Part: { valueType: 'Integer', noun: 'part', value: ({ part }) => Option.some(`${part}`) },
    Conformance: { valueType: 'Text', noun: 'conformance level', value: ({ conformance }) => Option.map(conformance, String.toUpperCase) },
    Version: { valueType: 'Text', noun: 'version', value: ({ designation }) => Option.some(designation) },
    Revision: { valueType: 'Integer', noun: 'revision year', value: ({ edition }) => Option.map(edition, (year) => `${year}`) },
} as const satisfies Record<string, { readonly valueType: string; readonly noun: string; readonly value: (identified: { readonly part: number; readonly conformance: Option.Option<string>; readonly designation: string; readonly edition: Option.Option<number> }) => Option.Option<string> }>;

const FAMILIES = {
    A: { spelling: '', namespace: 'http://www.aiim.org/pdfa/ns/id/', prefix: 'pdfaid', properties: { part: 'Part', conformance: 'Conformance', rev: 'Revision' }, modified: Option.none<string>(), editions: new Map([[4, 2020]]), extended: [1, 2, 3] },
    X: {
        spelling: 'x',
        namespace: 'http://www.npes.org/pdfx/ns/id/',
        prefix: 'pdfxid',
        properties: { GTS_PDFXVersion: 'Version' },
        modified: Option.none<string>(),
        editions: new Map([
            [1, 2003],
            [3, 2003],
        ]),
        extended: [],
    },
    E: { spelling: 'e', namespace: 'http://www.aiim.org/pdfe/ns/id/', prefix: 'pdfe', properties: { ISO_PDFEVersion: 'Version' }, modified: Option.none<string>(), editions: new Map(), extended: [] },
    VT: { spelling: 'vt', namespace: 'http://www.npes.org/pdfvt/ns/id/', prefix: 'pdfvtid', properties: { GTS_PDFVTVersion: 'Version', GTS_PDFVTRev: 'Revision', rev: 'Revision' }, modified: Option.some('GTS_PDFVTModDate'), editions: new Map([[3, 2020]]), extended: [] },
    UA: { spelling: 'ua', namespace: 'http://www.aiim.org/pdfua/ns/id/', prefix: 'pdfuaid', properties: { part: 'Part', rev: 'Revision' }, modified: Option.none<string>(), editions: new Map([[2, 2024]]), extended: [] },
} as const satisfies Record<string, { readonly spelling: string; readonly namespace: string; readonly prefix: string; readonly properties: Record.ReadonlyRecord<string, keyof typeof ROLES>; readonly modified: Option.Option<string>; readonly editions: ReadonlyMap<number, number>; readonly extended: readonly number[] }>;

const LEVELS = ['1a', '1b', '2a', '2b', '2u', '3a', '3b', '3u', '4', '4e', '4f', 'x1a', 'x3', 'x4', 'x4p', 'x5g', 'x5n', 'x5pg', 'x6', 'x6n', 'x6p', 'e1', 'vt1', 'vt2', 'vt3', 'ua1', 'ua2'] as const satisfies readonly Levels[];

// --- [MODELS] --------------------------------------------------------------------------

const Spelling = Schema.TemplateLiteralParser([
    Schema.Union(Record.collect(FAMILIES, (family, { spelling }) => Schema.Literal(spelling).transform(family))),
    Schema.Int,
    Schema.String.check(Schema.isPattern(/^\p{Ll}*$/u)).pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.transform(Option.getOrElse(() => '')) })),
]);

const Literals = Schema.Literals<[Levels] extends [(typeof LEVELS)[number]] ? typeof LEVELS : never>(LEVELS);

const facts = Effect.runSync(Schema.decodeUnknownEffect(Schema.Record(Literals, Spelling))(Record.fromIterableWith(LEVELS, (level) => [level, level])).pipe(Effect.map(Record.map(([family, part, conformance]) => ({ family, part, conformance })))));

const designation = (standard: typeof Literals.Type) => {
    const { family, part, conformance } = facts[standard];
    const name = `PDF/${family}-${part}${Option.getOrElse(conformance, () => '')}`;
    return Option.fromUndefinedOr(FAMILIES[family].editions.get(part)).pipe(
        Option.filter(() => !Record.values<string, keyof typeof ROLES>(FAMILIES[family].properties).includes('Revision')),
        Option.match({ onNone: () => name, onSome: (year) => `${name}:${year}` }),
    );
};

const identification = (standard: typeof Literals.Type) => {
    const { family, part, conformance } = facts[standard];
    const { namespace, prefix, properties, editions } = FAMILIES[family];
    const identified = { part, conformance, designation: designation(standard), edition: Option.fromUndefinedOr(editions.get(part)) };
    return { namespace, prefix, properties: Record.map<string, keyof typeof ROLES, Option.Option<string>>(properties, (role) => ROLES[role].value(identified)) };
};

const Claim = Schema.Struct({ namespace: Schema.String, prefix: Schema.String, properties: Schema.Record(Schema.String, Schema.String) }).pipe(
    Schema.decodeTo(Literals, {
        decode: SchemaGetter.transformEffect((claim, options) =>
            Array.findFirst(LEVELS, (standard) => {
                const { namespace, properties } = identification(standard);
                return namespace === claim.namespace && Record.every(properties, (value, key) => Equal.equals(value, Record.get(claim.properties, key)));
            }).pipe(
                Effect.fromOption,
                Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'a PDF standard identification' }, claim, options)),
            ),
        ),
        encode: SchemaGetter.transform((standard) => {
            const { properties, ...named } = identification(standard);
            return { ...named, properties: Record.getSomes(properties) };
        }),
    }),
);

const Standard = Object.assign(Literals, {
    Claim,
    facts,
    designation,
    of: Schema.decodeUnknownOption(Claim),
    claim: (standard: typeof Literals.Type, at: DateTime.Utc) => {
        const { properties, ...named } = identification(standard);
        const stamped = FAMILIES[facts[standard].family].modified.pipe(
            Option.toArray,
            Record.fromIterableWith((key) => [key, DateTime.formatIso(at).replace(/\.\d+(?=Z$)/u, '')]),
        );
        return { ...named, properties: { ...Record.getSomes(properties), ...stamped } };
    },
    extensions: (standards: readonly (typeof Literals.Type)[]) => {
        const claimed = standards.map((standard) => facts[standard]);
        return pipe(
            claimed.filter(({ family }) => claimed.some((other) => other.family !== family && Array.contains(FAMILIES[other.family].extended, other.part))),
            Array.dedupeWith((left, right) => left.family === right.family),
            Array.map(({ family }) => {
                const { namespace, prefix, properties, modified } = FAMILIES[family];
                return {
                    schema: `PDF/${family} identification schema`,
                    namespaceURI: namespace,
                    prefix,
                    property: [
                        ...Record.collect<string, keyof typeof ROLES, { readonly name: string; readonly valueType: string; readonly noun: string }>(properties, (name, role) => ({ name, valueType: ROLES[role].valueType, noun: ROLES[role].noun })),
                        ...modified.pipe(
                            Option.map((name) => ({ name, valueType: 'Date', noun: 'modification date' })),
                            Option.toArray,
                        ),
                    ].map(({ name, valueType, noun }) => ({ name, valueType, category: 'internal', description: `PDF/${family} ${noun}` })),
                };
            }),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Standard };
