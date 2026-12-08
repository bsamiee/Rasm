import { DateTime, Effect, Equal, Option, pipe, Record, Schema, SchemaGetter, SchemaIssue, String } from 'effect';
import type { CheckOnlyLevel, Level } from 'kura-pdf-wasm';
import type { ValidationProfile } from 'page-validation-wasm';

// --- [TYPES] ---------------------------------------------------------------------------

type Levels = Exclude<Level, 'none'> | CheckOnlyLevel | `${ValidationProfile}` | 'ua2';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FAMILIES = {
    A: { spelling: '', namespace: 'http://www.aiim.org/pdfa/ns/id/', prefix: 'pdfaid', version: Option.none(), revisions: ['rev'], modified: Option.none(), editions: new Map([[4, 2020]]) },
    X: {
        spelling: 'x',
        namespace: 'http://www.npes.org/pdfx/ns/id/',
        prefix: 'pdfxid',
        version: Option.some('GTS_PDFXVersion'),
        revisions: [],
        modified: Option.none(),
        editions: new Map([
            [1, 2003],
            [3, 2003],
        ]),
    },
    E: { spelling: 'e', namespace: 'http://www.aiim.org/pdfe/ns/id/', prefix: 'pdfe', version: Option.some('ISO_PDFEVersion'), revisions: [], modified: Option.none(), editions: new Map() },
    VT: { spelling: 'vt', namespace: 'http://www.npes.org/pdfvt/ns/id/', prefix: 'pdfvtid', version: Option.some('GTS_PDFVTVersion'), revisions: ['GTS_PDFVTRev', 'rev'], modified: Option.some('GTS_PDFVTModDate'), editions: new Map([[3, 2020]]) },
    UA: { spelling: 'ua', namespace: 'http://www.aiim.org/pdfua/ns/id/', prefix: 'pdfuaid', version: Option.none(), revisions: ['rev'], modified: Option.none(), editions: new Map([[2, 2024]]) },
} as const satisfies Record<string, { readonly spelling: string; readonly namespace: string; readonly prefix: string; readonly version: Option.Option<string>; readonly revisions: readonly string[]; readonly modified: Option.Option<string>; readonly editions: ReadonlyMap<number, number> }>;

const LEVELS = ['1a', '1b', '2a', '2b', '2u', '3a', '3b', '3u', '4', '4e', '4f', 'x1a', 'x3', 'x4', 'x4p', 'x5g', 'x5n', 'x5pg', 'x6', 'x6n', 'x6p', 'e1', 'vt1', 'vt2', 'vt3', 'ua1', 'ua2'] as const satisfies readonly Levels[];

// --- [MODELS] --------------------------------------------------------------------------

const Spelling = Schema.TemplateLiteralParser([
    Schema.Union(Record.collect(FAMILIES, (family, { spelling }) => Schema.Literal(spelling).transform(family))),
    Schema.Int,
    Schema.String.check(Schema.isPattern(/^\p{Ll}*$/u)).pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.transform(Option.getOrElse(() => '')) })),
]);

const Literals = Schema.Literals<[Levels] extends [(typeof LEVELS)[number]] ? typeof LEVELS : never>(LEVELS);

const facts = (standard: typeof Literals.Type) =>
    Schema.decodeEffect(Spelling)(standard).pipe(
        Effect.orDie,
        Effect.map(([family, part, conformance]) => ({ family, part, conformance })),
    );

const designation = (standard: typeof Literals.Type) =>
    Effect.map(facts(standard), ({ family, part, conformance }) => {
        const name = `PDF/${family}-${part}${Option.getOrElse(conformance, () => '')}`;
        return Option.fromUndefinedOr(FAMILIES[family].editions.get(part)).pipe(
            Option.filter(() => FAMILIES[family].revisions.length === 0),
            Option.match({ onNone: () => name, onSome: (year) => `${name}:${year}` }),
        );
    });

const identification = Effect.fnUntraced(function* (standard: typeof Literals.Type) {
    const { family, part, conformance } = yield* facts(standard);
    const { namespace, prefix, version, revisions, editions } = FAMILIES[family];
    const designated = yield* designation(standard);
    const properties: Record.ReadonlyRecord<string, Option.Option<string>> = {
        ...Option.match(version, { onNone: () => ({ part: Option.some(`${part}`), conformance: Option.map(conformance, String.toUpperCase) }), onSome: (key) => ({ [key]: Option.some(designated) }) }),
        ...Record.fromIterableWith(revisions, (key) => [key, Option.map(Option.fromUndefinedOr(editions.get(part)), (year) => `${year}`)]),
    };
    return { namespace, prefix, properties };
});

const Claim = Schema.Struct({ namespace: Schema.String, prefix: Schema.String, properties: Schema.Record(Schema.String, Schema.String) }).pipe(
    Schema.decodeTo(Literals, {
        decode: SchemaGetter.transformEffect((claim, options) =>
            Effect.findFirst(LEVELS, (standard) => Effect.map(identification(standard), ({ namespace, properties }) => namespace === claim.namespace && Record.every(properties, (value, key) => Equal.equals(value, Record.get(claim.properties, key))))).pipe(
                Effect.flatMap(Effect.fromOption),
                Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'a PDF standard identification' }, claim, options)),
            ),
        ),
        encode: SchemaGetter.transformEffect((standard) => Effect.map(identification(standard), ({ namespace, prefix, properties }) => ({ namespace, prefix, properties: Record.getSomes(properties) }))),
    }),
);

const Standard = Object.assign(Literals, {
    Claim,
    facts,
    designation,
    of: Schema.decodeUnknownOption(Claim),
    claim: Effect.fnUntraced(function* (standard: typeof Literals.Type, at: DateTime.Utc) {
        const { properties, ...claim } = yield* Schema.encodeEffect(Claim)(standard).pipe(Effect.orDie);
        const { family } = yield* facts(standard);
        const modified = pipe(
            FAMILIES[family].modified,
            Option.toArray,
            Record.fromIterableWith((key) => [key, DateTime.formatIso(at).replace(/\.\d+(?=Z$)/u, '')]),
        );
        return { ...claim, properties: { ...properties, ...modified } };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Standard };
