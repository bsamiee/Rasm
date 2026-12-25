import { Array, Effect, Number, Option, Order, Record, Schema, Struct, Tuple } from 'effect';
import type { PdfXValidationResult, validatePdfUA, validatePdfX } from 'pdfnative';
import { ConformanceEngine } from '#/conformance/engine';
import { Finding } from '#/conformance/finding';
import type { ValidationErrorKind, ValidationOptions } from '#/conformance/page-validation';
import { Standard } from '#/conformance/standard';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const ENGINE = 'page-validation';
const STRUCTURAL = { x4: ({ validatePdfX }) => validatePdfX, ua1: ({ validatePdfUA }) => validatePdfUA } as const satisfies Partial<Record<Standard, (checks: { readonly validatePdfX: typeof validatePdfX; readonly validatePdfUA: typeof validatePdfUA }) => (bytes: Uint8Array) => PdfXValidationResult>>;
const FAILURES = { input_io: { _tag: 'Engine', engine: ENGINE }, parser: { _tag: 'Malformed' }, safety_limit: { _tag: 'Unsupported', engine: ENGINE }, profile: { _tag: 'Unsupported', engine: ENGINE }, unknown: { _tag: 'Engine', engine: ENGINE } } as const satisfies Record<ValidationErrorKind, PdfError['reason']>;

// --- [TYPES] ---------------------------------------------------------------------------

const Rest = [Schema.Record(Schema.String, Schema.Unknown)] as const;

const Conditions = Schema.StructWithRest(Schema.Struct({ check: Schema.NonEmptyString, op: Schema.NonEmptyString }), Rest).pipe(Schema.Array);

const Profile = Schema.StructWithRest(
    Schema.Struct({
        'kura-profile': Schema.Literal(1),
        name: Schema.optionalKey(Schema.String),
        description: Schema.optionalKey(Schema.String),
        variables: Schema.StructWithRest(Schema.Struct({ name: Schema.NonEmptyString }), Rest).pipe(Schema.Array, Schema.optionalKey),
        checks: Schema.StructWithRest(Schema.Struct({ name: Schema.NonEmptyString, severity: Schema.Literals(['info', 'warning', 'error']).transform(Finding.Severity.literals), all: Schema.optionalKey(Conditions), any: Schema.Struct({ all: Conditions }).pipe(Schema.Array, Schema.optionalKey) }), Rest).pipe(
            Schema.Array,
            Schema.optionalKey,
        ),
        fixes: Schema.StructWithRest(Schema.Struct({ fix: Schema.NonEmptyString }), Rest).pipe(Schema.Array, Schema.optionalKey),
    }),
    Rest,
);

class ConformanceReport extends Schema.Class<ConformanceReport, { readonly brand: unique symbol }>('ConformanceReport')({ compliant: Schema.Boolean, findings: Schema.Array(Finding) }) {
    static readonly Profile = Schema.fromJsonString(Profile);

    static readonly convert = Effect.fn('ConformanceReport.convert')(function* (document: Document, standard: Standard, options: Omit<Parameters<typeof ConformanceEngine.run>[1]['options'], 'password'> = {}) {
        const { pdf, findings } = yield* ConformanceEngine.run(yield* document.bytes, { level: Option.some(standard), options: { ...options, ...unlocked(document) }, check: false });
        const converted = yield* Effect.fromOption(Option.fromUndefinedOr(pdf), () => PdfError.of({ _tag: 'Engine', engine: 'kura' }, Standard.designation(standard)));
        return { document: yield* Document.open(converted), findings };
    });

    static readonly validate = Effect.fn('ConformanceReport.validate')(function* (document: Document, standard: Standard, { limits }: Pick<ValidationOptions, 'limits'> = {}) {
        const subject = Standard.designation(standard);
        const bytes = yield* document.bytes;
        const engine = yield* Effect.tryPromise({ try: () => import('#/conformance/page-validation'), catch: PdfError.from({ _tag: 'Unavailable' }, ENGINE) });
        const encrypted = yield* document.use('encryption', (pdf) => !pdf.getTrailer().get('Encrypt').isNull());
        const profile = encrypted ? undefined : Record.values(engine.ValidationProfile).find((value: string) => value === standard);
        const checked = ConformanceEngine.run(bytes, { level: Option.some(standard), options: unlocked(document), check: true }).pipe(
            Effect.map(({ compliant = false, findings }) => [{ compliant, findings }]),
            Effect.catchReason('PdfError', 'Unsupported', (_, error) => (profile === undefined ? Effect.fail(error) : Effect.succeed([]))),
        );
        const validated = Effect.forEach(Array.fromNullishOr(profile), (covered) =>
            Effect.map(Effect.tryPromise({ try: () => engine.validatePdfBytes(bytes, { profile: covered, ...(limits !== undefined && { limits }) }), catch: (cause) => PdfError.of(cause instanceof engine.PageError ? FAILURES[cause.kind] : FAILURES.unknown, subject, cause) }), ({ isCompliant, failures }) => ({
                compliant: isCompliant,
                findings: failures.map(({ ruleId, message, locations }) =>
                    Finding.make({ code: ruleId, detail: message, severity: 'Error', pages: Array.sort(Array.dedupe(locations.flatMap(Struct.get('pageNumbers'))), Order.Number).map(Number.decrement), fixed: false, clause: Option.map(decodeRule(ruleId), Tuple.get(2)), source: ENGINE }),
                ),
            })),
        );
        const inspected = Effect.forEach(
            Struct.keys(STRUCTURAL).filter((covered) => covered === standard),
            (covered) =>
                Effect.map(Effect.tryPromise({ try: () => import('pdfnative').then((checks) => STRUCTURAL[covered](checks)(bytes)), catch: PdfError.from({ _tag: 'Engine', engine: 'pdfnative' }, subject) }), ({ valid, errors, warnings }) => ({
                    compliant: valid,
                    findings: Record.collect({ Error: errors, Warn: warnings }, (severity, messages) => messages.map((detail) => Finding.make({ code: standard, detail, severity, pages: [], fixed: false, clause: Option.none(), source: 'pdfnative' }))).flat(),
                })),
        );
        const verdicts = (yield* Effect.all([validated, checked, inspected], { concurrency: 'unbounded' })).flat();
        return ConformanceReport.make({ compliant: verdicts.every(({ compliant }) => compliant), findings: verdicts.flatMap(({ findings }) => findings) });
    });

    static readonly preflight = Effect.fn('ConformanceReport.preflight')(function* (document: Document, profile: typeof Profile.Type, { pages, variables }: { readonly variables?: Readonly<Record<string, string>>; readonly pages?: readonly number[] } = {}) {
        const text = yield* encodeProfile(profile).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'preflight profile')));
        const { findings } = yield* ConformanceEngine.run(yield* document.bytes, { level: Option.none(), options: unlocked(document), check: true, profile: text, ...(variables !== undefined && { vars: variables }) });
        const kept = pages === undefined ? findings : findings.filter((finding) => finding.pages.length === 0 || finding.pages.some((page) => pages.includes(page)));
        return ConformanceReport.make({ compliant: kept.every(({ severity }) => severity !== 'Error'), findings: kept });
    });

    get counts(): Record<(typeof Finding.Severity.literals)[number], number> {
        return Record.fromIterableWith(Finding.Severity.literals, (severity) => [severity, Array.countBy(this.findings, (finding) => finding.severity === severity)]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRule = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([Schema.NonEmptyString, ':', Schema.NonEmptyString, ':', Schema.Int]));
const encodeProfile = Schema.encodeEffect(ConformanceReport.Profile);

const unlocked = ({ password }: Document) => (password === undefined ? {} : { password });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConformanceReport };
