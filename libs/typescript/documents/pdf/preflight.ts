import { Array, Effect, Option, Record, Schema, Struct } from 'effect';
import { CHECK_ONLY_LEVELS, type KuraCheckResult, LEVELS } from 'kura-pdf';
import { type SafetyLimitsOptions, type ValidationFailure, validatePdfBytes, ValidationProfile } from 'page-validation-wasm';
import { validatePdfUA, validatePdfX } from 'pdfnative';
import { PdfDocument } from '#/document';
import { PdfError } from '#/errors';
import { Kura } from '#/kura';
import { Paper } from '#/paper';

// --- [TYPES] ---------------------------------------------------------------------------

type Inspection = Effect.Success<ReturnType<PdfDocument['Service']['inspect']>>;

type Rule<Subject> = Pick<PreflightFinding, 'code' | 'severity' | 'category' | 'guidance'> & { readonly find: (subject: Subject, rules: Rules) => readonly string[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MILLIMETRES = new Intl.NumberFormat(undefined, { style: 'unit', unit: 'millimeter', maximumFractionDigits: 2 });

const STRUCTURAL = { PDFX4: { validate: validatePdfX, category: 'conformance' }, PDFUA: { validate: validatePdfUA, category: 'structure' } } as const;

const BASE_RULES = {
    requireTrimOrArtBox: false,
    requireEmbeddedFonts: true,
    warnUnsubsettedFonts: false,
    forbidDeviceRgb: false,
    requireOutputIntent: false,
    forbidTransparency: false,
    forbidUnflattenedWidgets: false,
    warnAnnotations: false,
    warnOverprint: false,
    minBleedPoints: 0,
    minImageDpi: 0,
    minBitmapDpi: 0,
    maxSpotColors: Option.none(),
    minHairlinePoints: 0,
    structural: Option.none(),
    pageValidation: Option.none(),
    kuraLevel: Option.none(),
} satisfies Rules;

const PRINT_RULES = { ...BASE_RULES, requireTrimOrArtBox: true, minBleedPoints: Paper.convert(3, 'mm', 'pt'), minImageDpi: 300, requireOutputIntent: true, minHairlinePoints: 0.25, forbidUnflattenedWidgets: true, warnAnnotations: true, warnOverprint: true };

const PROFILES = {
    'print-cmyk': { ...PRINT_RULES, warnUnsubsettedFonts: true, minBitmapDpi: 600, forbidDeviceRgb: true },
    'pdfx-1a': { ...PRINT_RULES, minBitmapDpi: 600, forbidDeviceRgb: true, forbidTransparency: true, kuraLevel: Option.some('x1a') },
    'pdfx-3': { ...PRINT_RULES, forbidTransparency: true, kuraLevel: Option.some('x3') },
    'pdfx-4': { ...PRINT_RULES, minBitmapDpi: 600, structural: Option.some('PDFX4'), kuraLevel: Option.some('x4') },
    'pdfx-6': { ...PRINT_RULES, minBitmapDpi: 600, kuraLevel: Option.some('x6') },
    'pdfa-1a': { ...BASE_RULES, forbidTransparency: true, pageValidation: Option.some(ValidationProfile.PDF_A_1A), kuraLevel: Option.some('1a') },
    'pdfa-1b': { ...BASE_RULES, forbidTransparency: true, pageValidation: Option.some(ValidationProfile.PDF_A_1B), kuraLevel: Option.some('1b') },
    'pdfa-2a': { ...BASE_RULES, pageValidation: Option.some(ValidationProfile.PDF_A_2A), kuraLevel: Option.some('2a') },
    'pdfa-2b': { ...BASE_RULES, pageValidation: Option.some(ValidationProfile.PDF_A_2B), kuraLevel: Option.some('2b') },
    'pdfa-2u': { ...BASE_RULES, pageValidation: Option.some(ValidationProfile.PDF_A_2U), kuraLevel: Option.some('2u') },
    'pdfa-3a': { ...BASE_RULES, pageValidation: Option.some(ValidationProfile.PDF_A_3A), kuraLevel: Option.some('3a') },
    'pdfa-3b': { ...BASE_RULES, pageValidation: Option.some(ValidationProfile.PDF_A_3B), kuraLevel: Option.some('3b') },
    'pdfa-3u': { ...BASE_RULES, pageValidation: Option.some(ValidationProfile.PDF_A_3U), kuraLevel: Option.some('3u') },
    'pdfa-4': { ...BASE_RULES, kuraLevel: Option.some('4') },
    'pdfua-1': { ...BASE_RULES, structural: Option.some('PDFUA'), pageValidation: Option.some(ValidationProfile.PDF_UA_1) },
    custom: BASE_RULES,
} satisfies Record<string, Rules>;

// --- [MODELS] --------------------------------------------------------------------------

const Count = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

class Rules extends Schema.Opaque<Rules>()(
    Schema.Struct({
        requireTrimOrArtBox: Schema.Boolean,
        requireEmbeddedFonts: Schema.Boolean,
        warnUnsubsettedFonts: Schema.Boolean,
        forbidDeviceRgb: Schema.Boolean,
        requireOutputIntent: Schema.Boolean,
        forbidTransparency: Schema.Boolean,
        forbidUnflattenedWidgets: Schema.Boolean,
        warnAnnotations: Schema.Boolean,
        warnOverprint: Schema.Boolean,
        minBleedPoints: NonNegative,
        minImageDpi: NonNegative,
        minBitmapDpi: NonNegative,
        maxSpotColors: Schema.Option(Count),
        minHairlinePoints: NonNegative,
        structural: Schema.Option(Schema.Literals(Struct.keys(STRUCTURAL))),
        pageValidation: Schema.Option(Schema.Enum(ValidationProfile)),
        kuraLevel: Schema.Option(Schema.Literals([...LEVELS, ...CHECK_ONLY_LEVELS])),
    }),
) {}

class PreflightFinding extends Schema.Opaque<PreflightFinding>()(
    Schema.Struct({
        code: Schema.NonEmptyString,
        severity: Schema.Literals(['error', 'warning', 'info']),
        category: Schema.Literals(['boxes', 'bleed', 'fonts', 'images', 'color', 'transparency', 'hairlines', 'conformance', 'metadata', 'structure']),
        source: PdfError.fields.reason.cases.Engine.fields.engine,
        page: Schema.optionalKey(Count),
        message: Schema.String,
        guidance: Schema.optionalKey(Schema.String),
    }),
) {}

class PdfPreflight extends Schema.Class<PdfPreflight, { readonly brand: unique symbol }>('PdfPreflight')({
    profile: Schema.Literals(Struct.keys(PROFILES)),
    rules: Rules,
    pageCount: Count,
    engines: Schema.Array(PdfError.fields.reason.cases.Engine.fields.engine),
    findings: Schema.Array(PreflightFinding),
}) {
    static readonly run = Effect.fn('PdfPreflight.run')(function* (bytes: Uint8Array, { profile = 'pdfx-4', ...options }: { readonly profile?: PdfPreflight['profile']; readonly rules?: Partial<Rules>; readonly limits?: Partial<SafetyLimitsOptions>; readonly password?: string } = {}) {
        const documents = yield* PdfDocument;
        const kura = yield* Kura;
        const rules = yield* Schema.decodeEffect(Rules)({ ...PROFILES[profile], ...options.rules });
        const { inspection, structural, validation, conformance } = yield* Effect.all(
            {
                inspection: documents.inspect(bytes, { ...Struct.pick(options, ['password']), hairline: rules.minHairlinePoints }),
                structural: validateStructure(bytes, rules.structural),
                validation: rules.pageValidation.pipe(
                    Option.toArray,
                    Effect.forEach((validationProfile) => Effect.tryPromise({ try: () => validatePdfBytes(bytes, { profile: validationProfile, ...Struct.pick(options, ['limits']) }), catch: PdfError.of({ _tag: 'Engine', engine: 'page-validation-wasm' }, 'PdfPreflight.run') })),
                ),
                conformance: rules.kuraLevel.pipe(
                    Option.toArray,
                    Effect.forEach((level) => kura.check(bytes, level, Struct.pick(options, ['password']))),
                ),
            },
            { concurrency: 'unbounded' },
        );
        return PdfPreflight.make({
            profile,
            rules,
            pageCount: inspection.metadata.pageCount,
            engines: ['mupdf', ...rules.structural.pipe(Option.as('pdfnative' as const), Option.toArray), ...rules.pageValidation.pipe(Option.as('page-validation-wasm' as const), Option.toArray), ...rules.kuraLevel.pipe(Option.as(kura.engine), Option.toArray)],
            findings: [...evaluate(inspection, rules), ...structural, ...validation.flatMap(({ failures }) => failures.map(readFailure)), ...conformance.flatMap((result) => readConformance(result, kura.engine))],
        });
    });

    get passed(): boolean {
        return this.findings.every(({ severity }) => severity !== 'error');
    }

    get summary() {
        return Record.fromIterableWith(PreflightFinding.fields.severity.literals, (severity) => [severity, Array.countBy(this.findings, (finding) => finding.severity === severity)]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const lowResolution = (page: Inspection['pages'][number], rules: Rules, severe: boolean) =>
    page.images.flatMap((image) => {
        const dpi = Math.min(image.dpiX, image.dpiY);
        const threshold = ((image.bitsPerComponent === 1 || image.imageMask) && rules.minBitmapDpi) || rules.minImageDpi;
        return [`Image of ${image.widthPixels}×${image.heightPixels} px reaches ${Math.round(dpi)} DPI, below ${threshold} DPI.`].filter(() => dpi > 0 && dpi + 1 < threshold && dpi < threshold / 2 === severe);
    });

const PAGE_RULES: readonly Rule<Inspection['pages'][number]>[] = [
    {
        code: 'MISSING_TRIM_OR_ART_BOX',
        severity: 'error',
        category: 'boxes',
        guidance: 'Define a TrimBox with the finished page size after cutting.',
        find: ({ boxes }, rules) => ['Page has neither a TrimBox nor an ArtBox.'].filter(() => rules.requireTrimOrArtBox && Option.isNone(Option.firstSomeOf([boxes.trim, boxes.art]))),
    },
    { code: 'BOTH_TRIM_AND_ART_BOX', severity: 'warning', category: 'boxes', find: ({ boxes }) => Option.toArray(Option.all([boxes.trim, boxes.art])).map(() => 'Page defines both a TrimBox and an ArtBox, where PDF/X allows one.') },
    {
        code: 'BLEED_EXCEEDS_MEDIA',
        severity: 'error',
        category: 'boxes',
        find: ({ boxes }) =>
            Option.toArray(boxes.bleed)
                .filter((bleed) => !boxes.media.contains(bleed))
                .map(() => 'BleedBox extends outside the MediaBox.'),
    },
    {
        code: 'TRIM_EXCEEDS_BLEED_OR_MEDIA',
        severity: 'error',
        category: 'boxes',
        find: ({ boxes }) =>
            Option.toArray(boxes.trim)
                .filter((trim) => !Option.getOrElse(boxes.bleed, () => boxes.media).contains(trim))
                .map(() => 'TrimBox extends outside its BleedBox or MediaBox.'),
    },
    {
        code: 'INSUFFICIENT_BLEED',
        severity: 'warning',
        category: 'bleed',
        guidance: 'Expand the MediaBox or BleedBox outward from the TrimBox by the required bleed.',
        find: ({ boxes }, rules) =>
            Option.toArray(boxes.trim).flatMap((trim) => {
                const outer = Option.getOrElse(boxes.bleed, () => boxes.media);
                const smallest = Math.min(trim.x0 - outer.x0, trim.y0 - outer.y0, outer.x1 - trim.x1, outer.y1 - trim.y1);
                return [`Bleed reaches ${MILLIMETRES.format(Paper.convert(Math.max(0, smallest), 'pt', 'mm'))}, below ${MILLIMETRES.format(Paper.convert(rules.minBleedPoints, 'pt', 'mm'))}.`].filter(() => rules.minBleedPoints > 0 && smallest + 0.1 < rules.minBleedPoints);
            }),
    },
    {
        code: 'FONT_NOT_EMBEDDED',
        severity: 'error',
        category: 'fonts',
        guidance: 'Embed and subset every font before print or archival export.',
        find: ({ fonts }, rules) => fonts.filter((font) => rules.requireEmbeddedFonts && !font.embedded).map((font) => `Font ${font.baseFont} (${font.subtype}) is not embedded.`),
    },
    {
        code: 'FONT_NOT_SUBSETTED',
        severity: 'info',
        category: 'fonts',
        find: ({ fonts }, rules) => fonts.filter((font) => rules.warnUnsubsettedFonts && font.embedded && !font.subset && font.subtype !== 'Type3').map((font) => `Embedded font ${font.baseFont} is not subset.`),
    },
    { code: 'LOW_IMAGE_RESOLUTION', severity: 'error', category: 'images', guidance: 'Replace the image with a higher-resolution source or reduce its placed size.', find: (page, rules) => lowResolution(page, rules, true) },
    { code: 'LOW_IMAGE_RESOLUTION', severity: 'warning', category: 'images', guidance: 'Replace the image with a higher-resolution source or reduce its placed size.', find: (page, rules) => lowResolution(page, rules, false) },
    {
        code: 'DEVICE_RGB_DETECTED',
        severity: 'error',
        category: 'color',
        guidance: 'Convert RGB objects and images to the CMYK output profile.',
        find: (page, rules) => ['Page paints RGB color under a CMYK-only profile.'].filter(() => rules.forbidDeviceRgb && page.deviceRgb),
    },
    {
        code: 'SPOT_COLOR_LIMIT_EXCEEDED',
        severity: 'warning',
        category: 'color',
        find: ({ spotColors }, rules) =>
            Option.toArray(rules.maxSpotColors)
                .filter((limit) => spotColors.length > limit)
                .map((limit) => `Page uses ${spotColors.length} spot colors, above the limit of ${limit}: ${spotColors.join(', ')}.`),
    },
    {
        code: 'TRANSPARENCY_FORBIDDEN',
        severity: 'error',
        category: 'transparency',
        guidance: 'Flatten transparency, or target PDF/X-4 or PDF/A-2, which keep live transparency.',
        find: (page, rules) => [`Page holds live transparency (${page.blendModes.join(', ') || 'alpha or soft mask'}).`].filter(() => rules.forbidTransparency && page.transparency),
    },
    {
        code: 'HAIRLINE_STROKE_DETECTED',
        severity: 'warning',
        category: 'hairlines',
        guidance: 'Thicken strokes to the minimum hairline width for reliable plate imaging.',
        find: ({ hairlines, minStroke }, rules) => [`Page has ${hairlines.length} strokes thinner than ${rules.minHairlinePoints} pt, the thinnest ${Option.getOrElse(minStroke, () => 0).toFixed(3)} pt.`].filter(() => hairlines.length > 0),
    },
    {
        code: 'OVERPRINT_ACTIVE',
        severity: 'warning',
        category: 'color',
        guidance: 'Check overprint preview on separated plates so white or light artwork does not drop out on press.',
        find: (page, rules) => [['Graphics state enables overprint', ...page.overprintModes.map((mode) => `OPM ${mode}`)].join(', ')].filter(() => rules.warnOverprint && page.overprint),
    },
    {
        code: 'UNFLATTENED_WIDGETS',
        severity: 'error',
        category: 'structure',
        guidance: 'Flatten form fields through flattenForm or the open document bake before press output.',
        find: ({ annotations }, rules) => ['Page holds unflattened form widgets.'].filter(() => rules.forbidUnflattenedWidgets && annotations.some(({ type }) => type === 'Widget')),
    },
    {
        code: 'UNFLATTENED_ANNOTATIONS',
        severity: 'warning',
        category: 'structure',
        guidance: 'Bake or remove annotations before print submission.',
        find: ({ annotations }, rules) => [`Page holds ${annotations.length} annotations that may not print consistently.`].filter(() => rules.warnAnnotations && annotations.length > 0),
    },
];

const DOCUMENT_RULES: readonly Rule<Inspection['metadata']>[] = [
    {
        code: 'MISSING_OUTPUT_INTENT',
        severity: 'error',
        category: 'color',
        guidance: 'Embed a GTS_PDFX OutputIntent with an ICC output profile such as ISO Coated v2 or GRACoL.',
        find: ({ outputIntents }, rules) => ['Document declares no OutputIntent for press reproduction.'].filter(() => rules.requireOutputIntent && outputIntents.length === 0),
    },
    { code: 'REPAIRED_XREF', severity: 'warning', category: 'structure', guidance: 'Rewrite the PDF before print or archival submission.', find: ({ repaired }) => ['Cross-reference table needed repair on open.'].filter(() => repaired) },
];

const evaluate = (inspection: Inspection, rules: Rules): readonly PreflightFinding[] => [
    ...DOCUMENT_RULES.flatMap(({ find, ...rule }) => find(inspection.metadata, rules).map((message) => PreflightFinding.make({ ...rule, source: 'mupdf', message }))),
    ...Array.cartesian(inspection.pages, PAGE_RULES).flatMap(([page, { find, ...rule }]) => find(page, rules).map((message) => PreflightFinding.make({ ...rule, source: 'mupdf', page: page.pageIndex, message }))),
];

const validateStructure = (bytes: Uint8Array, structural: Rules['structural']) =>
    structural.pipe(
        Option.toArray,
        Effect.forEach((standard) =>
            Effect.try({ try: () => STRUCTURAL[standard].validate(bytes), catch: PdfError.of({ _tag: 'Engine', engine: 'pdfnative' }, 'PdfPreflight.run') }).pipe(
                Effect.map(({ errors, warnings }) => [
                    ...errors.map((message) => PreflightFinding.make({ code: `${standard}_STRUCTURAL_ERROR`, severity: 'error', category: STRUCTURAL[standard].category, source: 'pdfnative', message })),
                    ...warnings.map((message) => PreflightFinding.make({ code: `${standard}_STRUCTURAL_WARNING`, severity: 'warning', category: STRUCTURAL[standard].category, source: 'pdfnative', message })),
                ]),
            ),
        ),
        Effect.map(Array.flatten),
    );

const readFailure = ({ ruleId, category, message, guidance }: ValidationFailure) =>
    PreflightFinding.make({ code: ruleId, severity: 'error', category, source: 'page-validation-wasm', message, ...Option.fromNullOr(guidance).pipe(Option.match({ onNone: () => ({}), onSome: ({ possibleCause, suggestedFix }) => ({ guidance: `${possibleCause} ${suggestedFix}` }) })) });

const readConformance = (result: KuraCheckResult, source: Kura['Service']['engine']) => [
    ...result.issues.map((issue) => PreflightFinding.make({ code: issue.code, severity: result.compliant ? 'info' : 'error', category: 'conformance', source, message: issue.detail, ...(issue.fixed ? { guidance: 'Kura conversion to this level repairs it.' } : {}) })),
    ...result.analysis.map((entry) => PreflightFinding.make({ code: entry.code, severity: 'info', category: 'metadata', source, message: entry.detail })),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfPreflight };
